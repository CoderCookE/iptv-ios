// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// SettingsView.swift
//
// Settings — Checkpoint 1: playlist management (list, enable/disable,
// delete, Add Playlist with #EXTM3U validation, config-file import
// and export), the On Demand and Guide toggles, and the TMDB key field.
//
// The On Demand sources section (added later) lists every VOD
// playlist on its own — name, title count, enable toggle, remove —
// with a combined All on/off, an Add VOD playlist sheet (kind
// preset to On Demand), and the config-file import that loads the
// web app's config/playlists.json, which is where the On Demand
// sources live. The app itself still ships with no playlists.
// The TMDB key is typed in by the user and stored in the Keychain;
// the app only ever shows that a key is present and its last 4 characters.

import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    /// Archive / API On Demand sources imported from a config
    /// file's `onDemandSources` (see OnDemandSource). The `m3u`
    /// entries live as VOD playlists above, not here.
    @Query(sort: \OnDemandSource.createdAt) private var archiveSources: [OnDemandSource]
    @Query(sort: \WatchProviderPref.providerId) private var providerPrefs: [WatchProviderPref]
    @Query(sort: \ImportedVideo.importedAt) private var importedVideos: [ImportedVideo]
    /// Per-source title counts and the decades list, computed
    /// off-main by SettingsCatalogCountsStore and cached
    /// here. This view used to hold `@Query films: [VodFilm]`
    /// over the whole catalog and decode every film's
    /// sources in body getters — the Dec 8 Settings freeze
    /// (29.8s of main-thread hangs in body evaluation). Nil
    /// until the first pass lands: unknown counts render as
    /// "counting", never as a wrong zero.
    @State private var catalogCounts: SettingsCatalogCounts?
    /// Live channels played most recently, newest first — the
    /// Recently Watched list below (see RecentlyWatchedStore).
    /// Films and imported videos are not here: their history is
    /// the VodResume rows in On Demand → Continue Watching.
    @Query(sort: \RecentlyWatched.watchedAt, order: .reverse) private var recentlyWatched: [RecentlyWatched]
    @Query(sort: \ViewingProfile.createdAt) private var profiles: [ViewingProfile]
    @State private var showingAddPlaylist = false
    /// Kind the Add Playlist sheet opens with: .live from the Live
    /// TV playlists section, .vod from On Demand sources.
    @State private var addPlaylistKind: PlaylistKind = .live
    @State private var showingImporter = false
    @State private var importMessage: String?
    /// Exported config file waiting in the share sheet, if any,
    /// and the plain confirmation of what the export held and what
    /// it deliberately left out.
    @State private var exportShareURL: URL?
    @State private var showingExporter = false
    @State private var exportMessage: String?
    /// Live VPN state, for the VPN section below.
    @StateObject private var vpnMonitor = VpnMonitor.shared
    /// Time-only formatter for the VPN section's "Last checked".
    private static let vpnLastCheckedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none
        return formatter
    }()
    /// iCloud settings sync state, for the Sync section below.
    @StateObject private var icloudSync = ICloudSettingsSync.shared
    /// The app-level per-source load state (see
    /// SourceLoadStatus): the loaders publish in-flight progress
    /// here, and the source rows below read the same snapshots
    /// the Guide's load bar reads — one source of truth, two
    /// readers. Observed, never owned.
    @StateObject private var loadCenter = SourceLoadCenter.shared
    /// Slug of the playlist whose detail sheet is open, if any.
    /// A slug, not the row, because the sheet must survive the
    /// list re-rendering under it.
    @State private var detailPlaylistSlug: String?
    /// Whether the Recently Watched "Clear all" confirmation
    /// is showing.
    @State private var showingClearRecentlyWatched = false
    @State private var showingAddProfile = false
    @State private var newProfileName = ""
    @State private var showingRenameProfile = false
    @State private var renameName = ""
    @State private var showingDeleteProfile = false

    @State private var videoImportURL: String = ""
    @State private var isImportingVideo: Bool = false
    @State private var videoImportMessage: String?

    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
    /// The Guide's country, chosen here in Settings (the Guide
    /// has no country control of its own). Stored per profile
    /// via the settings snapshot, like the toggles above.
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry: String = ""
    /// Country codes present in the store, for the Guide
    /// section's Country picker (loaded in a task, light rows
    /// only — see GuideCatalog.countryCodes).
    @State private var guideCountryCodes: [String] = []
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true
    @AppStorage(AppSettingsKey.showTrending) private var showTrending: Bool = true
    @AppStorage(AppSettingsKey.showSuggestions) private var showSuggestions: Bool = true
    @AppStorage(AppSettingsKey.showFeatured) private var showFeatured: Bool = true
    @AppStorage(AppSettingsKey.showCuratedRails) private var showCuratedRails: Bool = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails: Bool = true
    /// One toggle per On Demand section / rail, all default on
    /// (see OnDemandView). The three hidden-rail sets hold the ids
    /// switched off in each family (see HiddenRailSet).
    @AppStorage(AppSettingsKey.showContinueWatching) private var showContinueWatching: Bool = true
    @AppStorage(AppSettingsKey.showImportedVideos) private var showImportedVideos: Bool = true
    @AppStorage(AppSettingsKey.showNewlyAdded) private var showNewlyAdded: Bool = true
    @AppStorage(AppSettingsKey.showHighestRated) private var showHighestRated: Bool = true
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails: Bool = true
    @AppStorage(AppSettingsKey.hiddenGenreRails) private var hiddenGenreRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenCuratedRails) private var hiddenCuratedRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenDecadeRails) private var hiddenDecadeRailsRaw: String = ""

    @State private var directoryProviders: [TmdbProvider] = []
    @State private var directoryLoaded = false
    @State private var directoryError: String?

    /// Providers grouped by the type each was last seen in
    /// (Free, Ads, Subscription, Rent, Buy, or Other when it has
    /// not been seen in a title yet), in the canonical order
    /// (see WatchProviderCategory). A provider turned off never
    /// appears in details or filters.
    private var groupedProviders: [(category: WatchProviderCategory, prefs: [WatchProviderPref])] {
        let grouped = Dictionary(grouping: providerPrefs, by: { WatchProviderCategory.canonical($0.lastSeenCategory) })
        return WatchProviderCategory.ordered.compactMap { category in
            guard let prefs = grouped[category] else { return nil }
            return (category: category, prefs: prefs.sorted { $0.name < $1.name })
        }
    }

    @State private var tmdbKeyInput: String = ""
    @State private var tmdbSavedLastFour: String? = KeychainHelper.tmdbAPIKeyLastFour
    /// Result of asking TMDB whether the saved key is accepted,
    /// shown under the Save button. Never contains the key itself.
    @State private var tmdbKeyStatus: String?
    @State private var tmdbKeyValid: Bool?
    @State private var isVerifyingKey = false

    /// Clear-TMDB-cache confirmation and result. Clearing deletes
    /// only TmdbCacheEntry rows — never the API key, favourites,
    /// playlists, or resume positions.
    @State private var showingClearCacheConfirm = false
    @State private var cacheClearMessage: String?
    /// Read-only cache health line for the TMDB cache section
    /// (stored count + newest/oldest fetch), loaded when the
    /// section appears and after a clear — so a dead cache is
    /// visible at a glance instead of inferred from empty rails.
    @State private var tmdbCacheStatsText: String?

    /// The active viewing profile: profiles share the playlists,
    /// a profile only decides which sources are switched on for it
    /// and which toggles are on. Nil before the Default profile is
    /// created at launch — then a source's own switch is used.
    private var activeProfile: ViewingProfile? {
        ProfileStore.activeProfile(profiles: profiles)
    }

    /// Binding for one playlist's on/off switch, for the active
    /// profile. The playlist row itself is never rewritten — only
    /// the profile's per-source map.
    private func playlistEnabledBinding(for playlist: UserPlaylist) -> Binding<Bool> {
        Binding(
            get: { ProfileStore.isPlaylistEnabled(playlist, profile: self.activeProfile) },
            set: { newValue in
                if let profile = self.activeProfile {
                    ProfileStore.setPlaylistEnabled(newValue, for: playlist, profile: profile, context: self.modelContext)
                } else {
                    playlist.isEnabled = newValue
                    try? self.modelContext.save()
                }
                // A source change rebuilds Trending / recommendations
                // against the new source set, so stale rail titles
                // from a switched-off source do not keep showing.
                Task { _ = await TmdbService.invalidateForSourceChange(container: self.modelContext.container) }
            }
        )
    }

    /// Binding for one Archive / API source's on/off switch, same
    /// rule — its id lives in the same per-source map.
    private func sourceEnabledBinding(for source: OnDemandSource) -> Binding<Bool> {
        Binding(
            get: { ProfileStore.isSourceEnabled(id: source.id, fallback: source.isEnabled, profile: self.activeProfile) },
            set: { newValue in
                if let profile = self.activeProfile {
                    ProfileStore.setSourceEnabled(newValue, id: source.id, profile: profile, context: self.modelContext)
                } else {
                    source.isEnabled = newValue
                    try? self.modelContext.save()
                }
                Task { _ = await TmdbService.invalidateForSourceChange(container: self.modelContext.container) }
            }
        )
    }

    /// Binding for one rail's on/off switch in a hidden-rail set
    /// (see HiddenRailSet): on means the rail shows. The set is
    /// read and written through the @AppStorage string's projected
    /// Binding, so the toggle persists like the other settings.
    private func railShownBinding(raw: Binding<String>, id: String) -> Binding<Bool> {
        Binding(
            get: { !HiddenRailSet.decode(raw.wrappedValue).contains(id) },
            set: { shown in
                var ids = HiddenRailSet.decode(raw.wrappedValue)
                if shown { ids.remove(id) } else { ids.insert(id) }
                raw.wrappedValue = HiddenRailSet.encode(ids)
            }
        )
    }

    /// Decades with at least 4 stored titles — the same threshold
    /// the On Demand tab uses for a decade rail — newest first, as
    /// "1990s" labels. A decade with fewer titles has no rail to
    /// hide yet, and its toggle appears here once the library
    /// grows. Computed from every stored film, either mode, so the
    /// list is stable while browsing; a decade that only appears
    /// in the other mode simply hides nothing until it does.
    private var decadesPresent: [String] {
        // From the cached counts pass (see catalogCounts) —
        // this used to bucket every stored film's year in a
        // body getter, over the whole-catalog @Query.
        catalogCounts?.decadesPresent ?? []
    }

    /// The 10 Archive / API On Demand sources from the web app's
    /// frozen config v2 (see KnownOnDemandSources) that have never
    /// been imported as rows — they only ever existed once a
    /// version-2 config file was imported, so a user who imported
    /// an older file saw only the 3 M3U sources and nothing
    /// anywhere said the other 10 were missing. Restored here
    /// (the Free/Rental/Buy sectioning commit rewrote this list
    /// and dropped the Add buttons the earlier fix had added):
    /// each gets an Add button that creates the row from the
    /// definition, no config file needed.
    private var missingKnownSources: [KnownOnDemandSources.Entry] {
        KnownOnDemandSources.all.filter { entry in
            !archiveSources.contains { $0.id == entry.id }
        }
    }

    /// Sources switched on that have no stored titles yet — the
    /// ones "Load missing titles" loads. Profile-aware, like the
    /// On Demand tab's own missing-titles load.
    private var unloadedEnabledSources: [OnDemandSource] {
        // While the counts pass hasn't landed, "no titles"
        // is unknown, not zero — listing every enabled
        // source as unloaded for a moment would flash the
        // Load-missing-titles section with the wrong rows.
        guard catalogCounts != nil else { return [] }
        return archiveSources.filter { source in
            ProfileStore.isSourceEnabled(id: source.id, fallback: source.isEnabled, profile: activeProfile)
                && (vodTitleCounts[source.id] ?? 0) == 0
        }
    }

    private var unloadedEnabledVodPlaylists: [UserPlaylist] {
        guard catalogCounts != nil else { return [] }
        return vodPlaylists.filter { playlist in
            ProfileStore.isPlaylistEnabled(playlist, profile: activeProfile)
                && (vodTitleCounts[playlist.slug] ?? 0) == 0
        }
    }

    @State private var isLoadingMissingTitles: Bool = false
    @State private var loadMissingMessage: String?

    /// Load every switched-on On Demand source that has no stored
    /// titles, and say what loaded and what failed — the same load
    /// the On Demand tab does on open, available from Settings so
    /// a 0-titles row can be fixed without guessing. Failures are
    /// recorded on each source and shown in its subtitle.
    private func loadMissingTitles() async {
        guard !isLoadingMissingTitles else { return }
        isLoadingMissingTitles = true
        defer { isLoadingMissingTitles = false }
        var loaded = 0
        var failed: [String] = []
        for playlist in unloadedEnabledVodPlaylists {
            do {
                loaded += try await PlaylistLoader.refreshVod(playlist, context: modelContext)
            } catch {
                playlist.lastFetchError = error.localizedDescription
                failed.append("\(playlist.name): \(error.localizedDescription)")
            }
        }
        for source in unloadedEnabledSources {
            do {
                loaded += try await OnDemandSourceLoader.refresh(source, context: modelContext)
            } catch {
                source.lastFetchError = error.localizedDescription
                failed.append("\(source.name): \(error.localizedDescription)")
            }
        }
        try? modelContext.save()
        if failed.isEmpty {
            loadMissingMessage = loaded > 0
                ? "Loaded \(loaded) title\(loaded == 1 ? "" : "s")."
                : "Nothing to load — every switched-on source already has titles."
        } else {
            loadMissingMessage = "Loaded \(loaded) title\(loaded == 1 ? "" : "s"). Failed: \(failed.joined(separator: "; "))"
        }
    }

    /// Live TV playlists — including `both` playlists, whose
    /// channels feed the Guide (their films feed On Demand). The
    /// On Demand (VOD) ones live in the On Demand sources section
    /// below, not mixed in here — except `both` playlists, which
    /// appear in both sections with ONE shared switch (see
    /// PlaylistKind): turning one off here hides it from On Demand
    /// too, and the section footer says so.
    private var livePlaylists: [UserPlaylist] {
        playlists.filter { $0.kind.isLive }
    }

    /// Every On Demand (VOD) playlist the user has added, in the
    /// order it was added — including `both` playlists, whose films
    /// feed On Demand (their channels feed the Guide). These are
    /// the On Demand sources. A `both` playlist appears here and
    /// in Live TV playlists with ONE shared switch: turning it off
    /// here hides it from the Guide too, and the section footer
    /// says so.
    private var vodPlaylists: [UserPlaylist] {
        playlists.filter { $0.kind.isVod }
    }

    /// Titles stored per On Demand source, from the cached
    /// counts pass (see catalogCounts / SettingsCatalogCounts).
    /// The pass tallies the stored sourceSlugs projection on a
    /// background context; nothing here touches a film.
    private var vodTitleCounts: [String: Int] {
        catalogCounts?.titleCounts ?? [:]
    }

    /// Titles stored from one On Demand source: films with at
    /// least one source from this playlist. A film merged from
    /// several sources counts for each of them. Nil while the
    /// first counts pass is still running — the subtitles
    /// render that as "counting", not as zero titles.
    private func vodTitleCount(for playlist: UserPlaylist) -> Int? {
        catalogCounts?.titleCounts[playlist.slug]
    }

    /// Titles stored from one Archive / API On Demand source:
    /// films with at least one source from this source. A film
    /// merged from several sources counts for each of them.
    private func archiveTitleCount(for source: OnDemandSource) -> Int? {
        catalogCounts?.titleCounts[source.id]
    }

    /// The counts pass's refresh boundary: the source set plus
    /// each source's last-load stamp. A load anywhere in the
    /// app stamps lastFetchedAt when it completes, so
    /// returning to Settings after loading titles elsewhere
    /// re-runs the pass exactly once; ordinary body passes
    /// never do.
    private var countsSignature: String {
        let playlistPart = playlists.map {
            "\($0.slug)@\($0.lastFetchedAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: ",")
        let archivePart = archiveSources.map {
            "\($0.id)@\($0.lastFetchedAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: ",")
        return playlistPart + "|" + archivePart
    }

    /// Run one counts pass and cache its values. The store
    /// is an actor with its own background context — this
    /// await never decodes or faults a film on the main
    /// thread.
    private func reloadCatalogCounts() async {
        let counts = await SettingsCatalogCountsStore(container: modelContext.container).load()
        catalogCounts = counts
    }

    /// Second line under an Archive / API source's name: its kind
    /// and title count, or why it has none yet. A load failure is
    /// shown plainly instead of a bare zero.
    private func archiveSubtitle(for source: OnDemandSource) -> String {
        let count = archiveTitleCount(for: source)
        let titles = count.map { "\($0) title\($0 == 1 ? "" : "s")" }
        if source.lastFetchedAt == nil {
            return "\(source.kindLabel) · Not loaded yet — tap “Load missing titles” below or open the On Demand tab"
        }
        if let error = source.lastFetchError {
            let titlesPart = titles.map { "\($0) · " } ?? ""
            return "\(source.kindLabel) · \(titlesPart)last load failed: \(error)"
        }
        return "\(source.kindLabel) · \(titles ?? "Counting titles…")"
    }

    /// Archive / API On Demand sources by type, for the
    /// sectioned On Demand sources list: Internet Archive
    /// collections, API sources (NASA), and anything else. A row
    /// with an unexpected type lands in Other sources — it is
    /// shown, never dropped.
    private var archiveCollections: [OnDemandSource] {
        archiveSources.filter { $0.type == .archive_collection }
    }

    private var apiSources: [OnDemandSource] {
        archiveSources.filter { $0.type == .archive_api }
    }

    private var otherArchiveSources: [OnDemandSource] {
        archiveSources.filter { $0.type != .archive_collection && $0.type != .archive_api }
    }

    /// One row for an M3U On Demand playlist: name, title count
    /// or load state, info button, and its on/off toggle.
    private func vodPlaylistRow(_ playlist: UserPlaylist) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                Text(vodSubtitle(for: playlist))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                detailPlaylistSlug = playlist.slug
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.borderless)
            Toggle("", isOn: playlistEnabledBinding(for: playlist))
            .labelsHidden()
        }
    }

    /// One row for an Archive / API On Demand source: name, kind
    /// and title count or load state, and its on/off toggle.
    private func archiveSourceRow(_ source: OnDemandSource) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                Text(archiveSubtitle(for: source))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: sourceEnabledBinding(for: source))
            .labelsHidden()
        }
    }

    /// Every On Demand source switched on, M3U playlists and
    /// Archive / API sources together — for the combined count.
    /// Profile-aware: the active profile's map wins.
    private var enabledSourceCount: Int {
        vodPlaylists.filter { ProfileStore.isPlaylistEnabled($0, profile: activeProfile) }.count
            + archiveSources.filter {
                ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: activeProfile)
            }.count
    }

    /// Every On Demand source, M3U playlists and Archive / API
    /// sources together — for the combined count.
    private var totalSourceCount: Int {
        vodPlaylists.count + archiveSources.count
    }

    /// Whether every On Demand source is switched on. False when
    /// there are no sources at all, so the All on/off button never
    /// offers "All off" on an empty list. Profile-aware.
    private var allSourcesOn: Bool {
        totalSourceCount > 0
            && vodPlaylists.allSatisfy { ProfileStore.isPlaylistEnabled($0, profile: activeProfile) }
            && archiveSources.allSatisfy {
                ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: activeProfile)
            }
    }

    /// Second line under an On Demand source's name: its title
    /// count, or why it has none yet. A load failure is shown
    /// plainly instead of a bare zero. Sign-in and VPN-only state
    /// are appended, so nothing the old Sources list showed is lost.
    private func vodSubtitle(for playlist: UserPlaylist) -> String {
        let count = vodTitleCount(for: playlist)
        let titles = count.map { "\($0) title\($0 == 1 ? "" : "s")" }
        var base: String
        if playlist.lastFetchedAt == nil {
            base = "Not loaded yet — tap “Load missing titles” below or open the On Demand tab"
        } else if let error = playlist.lastFetchError {
            base = titles.map { "\($0) · last load failed: \(error)" }
                ?? "Last load failed: \(error)"
        } else {
            base = titles ?? "Counting titles…"
        }
        // A load in flight right now (see SourceLoadStatus) —
        // the one state the row's stored fields can't show.
        let snapshot = loadSnapshot(for: playlist)
        if snapshot.isLoading {
            base += " · \(SourceLoadPresentation.label(for: snapshot, isVod: true))"
        }
        return base + playlistStateSuffix(for: playlist)
    }

    /// One source's load snapshot: the playlist row's facts +
    /// the center's in-flight progress for its slug (see
    /// SourceLoadStatus). A pure read.
    private func loadSnapshot(for playlist: UserPlaylist) -> SourceLoadSnapshot {
        SourceLoadState.snapshot(
            facts: SourceLoadFacts(playlist),
            progress: loadCenter.progress(for: playlist.slug))
    }

    /// The per-source load stage label (see
    /// SourceLoadPresentation) — the same wording the Guide's
    /// load bar uses.
    private func loadStageLabel(for playlist: UserPlaylist, isVod: Bool) -> String {
        SourceLoadPresentation.label(for: loadSnapshot(for: playlist), isVod: isVod)
    }

    /// " · Sign-in saved: … · VPN only · locked" (or "" when there
    /// is nothing to add): the auth / VPN-only / off state a
    /// playlist row shows, so the Live TV and On Demand rows carry
    /// everything the removed Sources list used to show.
    private func playlistStateSuffix(for playlist: UserPlaylist) -> String {
        var parts: [String] = []
        if playlist.authKind != .none {
            parts.append("Sign-in saved: \(playlist.authKind.label)")
        }
        if playlist.vpnOnly {
            parts.append(vpnMonitor.isVpnDetected ? "VPN only · VPN connected"
                         : vpnMonitor.isPrivateRelayOnly ? "VPN only · locked (Private Relay only)"
                         : "VPN only · locked")
        }
        if !ProfileStore.isPlaylistEnabled(playlist, profile: activeProfile) { parts.append("Off") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    /// One line per playlist for the Live TV playlists rows: kind,
    /// sign-in state, VPN-only state, and whether it is switched
    /// on. There is no separate Sources list any more — each
    /// playlist lives in its kind section(s), and the info button
    /// on its row opens the same detail sheet the Sources list
    /// used to open.
    private func sourceSubtitle(for playlist: UserPlaylist) -> String {
        var parts: [String] = [playlist.kind.label]
        parts.append(playlist.authKind == .none
                     ? "No sign-in"
                     : "Sign-in saved: \(playlist.authKind.label)")
        // The load stage, from the shared per-source load state
        // (see SourceLoadStatus) — the same snapshot the Guide's
        // load bar reads: "Not loaded", "Loading guide… 3,200
        // programmes", "Guide loaded", "Load failed — …".
        parts.append(loadStageLabel(for: playlist, isVod: false))
        if playlist.vpnOnly {
            parts.append(vpnMonitor.isVpnDetected ? "VPN only · VPN connected"
                         : vpnMonitor.isPrivateRelayOnly ? "VPN only · locked (Private Relay only)"
                         : "VPN only · locked")
        }
        if !ProfileStore.isPlaylistEnabled(playlist, profile: activeProfile) { parts.append("Off") }
        return parts.joined(separator: " · ")
    }

    /// Dot colour and status text for the Settings → VPN section,
    /// from the distinguished `vpnState`: green only for a real
    /// managed VPN, amber for Private Relay only, red for nothing.
    private var vpnDotColor: Color {
        switch vpnMonitor.vpnState {
        case .managedVpn: return .green
        case .relayOnly: return .orange
        case .none: return .red
        }
    }

    private var vpnStatusText: String {
        switch vpnMonitor.vpnState {
        case .managedVpn: return "Managed VPN detected"
        case .relayOnly: return "Private Relay only — no managed VPN"
        case .none: return "No VPN detected"
        }
    }

    var body: some View {
        NavigationStack {
            List {
                // On Demand sources, sectioned by type — M3U
                // playlists, Archive collections, API sources —
                // instead of one flat list mixing them. The
                // combined count and All on/off live in the first
                // section; each type section has its own rows.
                // (Section headers use the content/header/footer
                // form: the string-title form has no footer
                // overload, which Xcode rejects — see the Live TV
                // playlists fix.)
                Group {
                    if vodPlaylists.isEmpty && archiveSources.isEmpty {
                        Section {
                            Text("No On Demand sources yet. Import the config file below, or add one by URL.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("Add VOD playlist") {
                                addPlaylistKind = .vod
                                showingAddPlaylist = true
                            }
                            // The config import used to live in the removed
                            // Sources section — it moves here, since the
                            // config file is where the On Demand sources
                            // live (and it also carries the live playlists).
                            Button("Import config file (playlists.json)…") { showingImporter = true }
                            if let importMessage {
                                Text(importMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Export config…") { exportConfig() }
                            if let exportMessage {
                                Text(exportMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } header: {
                            Text("On Demand sources")
                        } footer: {
                            Text("One toggle per source. Turning a source off removes its titles from the grid, rails, search, Continue Watching, and counts; turning it back on restores them without re-downloading. A playlist marked Live + On Demand appears in both lists and has one switch — turning it off here hides it from the Guide and On Demand too. Copy config/playlists.json from the IPTV web app repo (CoderCookE/iptv) to this phone, then import it here — it holds the web app's playlists plus the 13 On Demand sources. Nothing is bundled in the app itself. A config file can carry an \"auth\" block per playlist (username + password, or a bearer token): on import those credentials are moved to the Keychain and never stored in the app's data. The file itself is plain text, so delete it from the phone after importing.")
                        }
                    } else {
                        Section {
                            HStack {
                                Text("\(enabledSourceCount) of \(totalSourceCount) on")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(allSourcesOn ? "All off" : "All on") {
                                    let turnOn = !allSourcesOn
                                    if let profile = activeProfile {
                                        ProfileStore.setAllPlaylistsEnabled(turnOn, playlists: vodPlaylists, profile: profile, context: modelContext)
                                        var settings = profile.settings
                                        for source in archiveSources {
                                            settings.sourceEnabled[source.id] = turnOn
                                        }
                                        profile.settings = settings
                                        try? modelContext.save()
                                    } else {
                                        for playlist in vodPlaylists { playlist.isEnabled = turnOn }
                                        for source in archiveSources { source.isEnabled = turnOn }
                                        try? modelContext.save()
                                    }
                                    Task { _ = await TmdbService.invalidateForSourceChange(container: modelContext.container) }
                                }
                                .font(.subheadline)
                            }
                            Button("Import config file (playlists.json)…") { showingImporter = true }
                            if let importMessage {
                                Text(importMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Export config…") { exportConfig() }
                            if let exportMessage {
                                Text(exportMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } header: {
                            Text("On Demand sources")
                        } footer: {
                            Text("One toggle per source. Turning a source off removes its titles from the grid, rails, search, Continue Watching, and counts; turning it back on restores them without re-downloading. A playlist marked Live + On Demand appears in both lists and has one switch — turning it off here hides it from the Guide and On Demand too. Copy config/playlists.json from the IPTV web app repo (CoderCookE/iptv) to this phone, then import it here — it holds the web app's playlists plus the 13 On Demand sources. Nothing is bundled in the app itself. A config file can carry an \"auth\" block per playlist (username + password, or a bearer token): on import those credentials are moved to the Keychain and never stored in the app's data. The file itself is plain text, so delete it from the phone after importing.")
                        }
                        if !vodPlaylists.isEmpty {
                            Section {
                                ForEach(vodPlaylists) { playlist in
                                    vodPlaylistRow(playlist)
                                }
                                .onDelete(perform: deleteVodPlaylists)
                                Button("Add VOD playlist") {
                                    addPlaylistKind = .vod
                                    showingAddPlaylist = true
                                }
                            } header: {
                                Text("M3U playlists")
                            }
                        }
                        if !archiveCollections.isEmpty {
                            Section {
                                ForEach(archiveCollections) { source in
                                    archiveSourceRow(source)
                                }
                                .onDelete(perform: deleteArchiveCollectionSources)
                            } header: {
                                Text("Archive collections")
                            }
                        }
                        if !apiSources.isEmpty {
                            Section {
                                ForEach(apiSources) { source in
                                    archiveSourceRow(source)
                                }
                                .onDelete(perform: deleteApiSources)
                            } header: {
                                Text("API sources")
                            }
                        }
                        if !otherArchiveSources.isEmpty {
                            Section {
                                ForEach(otherArchiveSources) { source in
                                    archiveSourceRow(source)
                                }
                                .onDelete(perform: deleteOtherArchiveSources)
                            } header: {
                                Text("Other sources")
                            }
                        }
                    }
                }

                // Sources from the web app's config that were never
                // imported: Add creates the row, no config file
                // needed. "Load missing titles" loads every
                // switched-on source that still shows 0 titles and
                // reports what loaded and what failed.
                if !missingKnownSources.isEmpty || !unloadedEnabledSources.isEmpty || !unloadedEnabledVodPlaylists.isEmpty {
                    Section {
                        ForEach(missingKnownSources) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                    Text("\(entry.kindLabel) · Not imported yet")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Add") {
                                    modelContext.insert(entry.makeSource())
                                    try? modelContext.save()
                                }
                            }
                        }
                        if !unloadedEnabledSources.isEmpty || !unloadedEnabledVodPlaylists.isEmpty {
                            Button("Load missing titles") {
                                Task { await loadMissingTitles() }
                            }
                            .disabled(isLoadingMissingTitles)
                            if isLoadingMissingTitles {
                                ProgressView("Loading missing titles…")
                            }
                            if let loadMissingMessage {
                                Text(loadMissingMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text(missingKnownSources.isEmpty ? "Missing titles" : "Not imported yet")
                    } footer: {
                        Text("These are the web app's On Demand sources that this phone has never imported. Adding one switches it on; tap Load missing titles to fetch its titles. A source that still shows 0 titles after loading says why in its subtitle.")
                    }
                }

                Section {
                    if livePlaylists.isEmpty {
                        Text("No live playlists yet. This app ships with none — add your own below.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(livePlaylists) { playlist in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(playlist.name)
                                Text(sourceSubtitle(for: playlist))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if playlist.vpnOnly, !vpnMonitor.isVpnDetected {
                                Image(systemName: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                detailPlaylistSlug = playlist.slug
                            } label: {
                                Image(systemName: "info.circle")
                            }
                            .buttonStyle(.borderless)
                            Toggle("", isOn: playlistEnabledBinding(for: playlist))
                            .labelsHidden()
                        }
                    }
                    .onDelete(perform: deleteLivePlaylists)
                    Button("Add Playlist") {
                        addPlaylistKind = .live
                        showingAddPlaylist = true
                    }
                } header: {
                    Text("Live TV playlists")
                } footer: {
                    Text("A playlist marked Live + On Demand also appears under On Demand sources, with one shared switch — turning it off here hides it from On Demand too. Tap the info button on a row to manage it — on/off, sign-in, VPN-only, or delete. Sign-in shows only that credentials are saved, never the secret itself.")
                }

                Section("Profile") {
                    Picker("Profile", selection: Binding(
                        get: { activeProfile?.id ?? "" },
                        set: { id in
                            if let target = profiles.first(where: { $0.id == id }) {
                                ProfileStore.switchProfile(to: target, profiles: profiles, context: modelContext)
                            }
                        }
                    )) {
                        ForEach(profiles) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                    }
                    Text("Profiles share your playlists — a profile only remembers which sources are shown and which filters are on. Switching applies that profile's settings; your playlists, films, and favourites stay the same.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Add profile…") { showingAddProfile = true }
                    if profiles.count > 1 {
                        Button("Rename this profile…") { renameName = activeProfile?.name ?? ""; showingRenameProfile = true }
                        Button("Delete this profile", role: .destructive) { showingDeleteProfile = true }
                    }
                }
                .alert("Add profile", isPresented: $showingAddProfile) {
                    TextField("Profile name", text: $newProfileName)
                    Button("Add") { addProfile() }
                    Button("Cancel", role: .cancel) { newProfileName = "" }
                } message: {
                    Text("The new profile starts as a copy of the settings on screen now.")
                }
                .alert("Rename profile", isPresented: $showingRenameProfile) {
                    TextField("Profile name", text: $renameName)
                    Button("Rename") { renameProfile() }
                    Button("Cancel", role: .cancel) { renameName = "" }
                }
                .alert("Delete this profile?", isPresented: $showingDeleteProfile) {
                    Button("Delete", role: .destructive) { deleteActiveProfile() }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("The profile's saved settings go with it. Your playlists, films, and favourites are shared and stay.")
                }

                Section("Sync") {
                    HStack {
                        Text("iCloud sync")
                        Spacer()
                        Text(icloudSync.isICloudAvailable ? "Available" : "Not available")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("Syncs: the Guide and On Demand toggles and defaults, the active profile and every profile's settings, and each playlist's VPN-only flag.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Never syncs: passwords and tokens (they stay in the Keychain on the device that entered them), the TMDB key, playlist contents, favourites, and resume positions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("This is Apple's iCloud Key-Value Storage — no server of ours, and no server of anyone's. It needs the iCloud capability on in Xcode and an iCloud account signed in; without either, settings stay on this device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Sync now") { Task { await icloudSync.syncNow() } }
                        .font(.subheadline)
                        .disabled(!icloudSync.isICloudAvailable)
                    if let last = icloudSync.lastSyncAt {
                        Text("Last synced \(last.formatted(date: .abbreviated, time: .shortened)).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let note = icloudSync.lastSyncNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("VPN") {
                    HStack(spacing: 10) {
                        // Status dot — deliberately large and obvious, not a
                        // footnote. It reads the distinguished `vpnState`,
                        // not the raw tunnel scan: green means a real
                        // managed VPN, amber means tunnel interfaces are
                        // up but none looks like a managed VPN (usually
                        // Apple Private Relay), red means no tunnel at
                        // all. The dot and the lock behaviour can never
                        // disagree, because gating reads the same state.
                        Circle()
                            .fill(vpnDotColor)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle()
                                    .stroke(vpnDotColor.opacity(0.35), lineWidth: 2)
                                    .frame(width: 20, height: 20)
                            )
                            .shadow(color: vpnDotColor.opacity(0.5), radius: 4)
                            .accessibilityHidden(true)
                        Text(vpnStatusText)
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundStyle(vpnDotColor)
                        Spacer()
                        if vpnMonitor.isChecking {
                            ProgressView()
                            Text("Checking…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if vpnMonitor.isPrivateRelayOnly {
                        Text("Tunnel interfaces are up, but none looks like a managed VPN — this is usually Apple Private Relay. Private Relay alone does not unlock VPN-only sources.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !vpnMonitor.managedConfigNames.isEmpty {
                        Text("Managed VPN configuration connected: \(vpnMonitor.managedConfigNames.joined(separator: ", ")).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !vpnMonitor.interfaceDetails.isEmpty {
                        ForEach(vpnMonitor.interfaceDetails) { detail in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(detail.name)
                                        .font(.subheadline)
                                    Text(detail.kindLabel)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(detail.seenViaTunnelScan && detail.seenViaProxySettings
                                         ? "Tunnel + proxy"
                                         : detail.seenViaProxySettings ? "Proxy settings" : "Tunnel scan")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                HStack {
                                    Text(detail.classification.label)
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                        .foregroundStyle(detail.classification == .managedVpn ? Color.green : Color.orange)
                                }
                                Text(detail.classificationReason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if detail.addresses.isEmpty {
                                    Text("No address assigned")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    ForEach(detail.addresses, id: \.self) { address in
                                        Text(address)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                    HStack {
                        Text("Network path")
                        Spacer()
                        Text(vpnMonitor.pathSummary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !vpnMonitor.pathInterfaceNames.isEmpty {
                        Text("Interfaces available: \(vpnMonitor.pathInterfaceNames.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Last checked")
                        Spacer()
                        Text(vpnMonitor.lastChecked.map { Self.vpnLastCheckedFormatter.string(from: $0) } ?? "Never")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("How the app tells a managed VPN from Apple Private Relay: a tunnel interface counts as a managed VPN only when the system has scoped proxy settings for it, or it carries a tunnel-assigned IPv4 address. An interface with neither is a system tunnel, most often Private Relay — Private Relay is an application-layer proxy, not a packet tunnel, but it still leaves utun interfaces up. iOS has no API that reports whether any VPN is connected, no API that says Private Relay is on, and no VPN server or profile name, so this is a best-effort distinction: a real VPN that sets neither signal reads as Private Relay only, and its sources stay locked. A VPN-only playlist is shown locked and cannot play unless a managed VPN is detected. No VPN of the app's own is ever created.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Check again") { vpnMonitor.refresh() }
                        .font(.subheadline)
                        .disabled(vpnMonitor.isChecking)
                }

                Section("TMDB API key") {
                    if let lastFour = tmdbSavedLastFour {
                        Text("Key saved ····\(lastFour)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("No TMDB API key saved yet. Paste your free TMDB API key below — film details, cast, and Where to watch need it.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    SecureField("TMDB API key", text: $tmdbKeyInput)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    HStack {
                        Button("Save key") { saveTmdbKey() }
                        .disabled(tmdbKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isVerifyingKey)
                        if tmdbSavedLastFour != nil {
                            Button("Remove key", role: .destructive) {
                                KeychainHelper.tmdbAPIKey = nil
                                tmdbSavedLastFour = nil
                                tmdbKeyStatus = nil
                                tmdbKeyValid = nil
                                directoryProviders = []
                                directoryError = nil
                                directoryLoaded = false
                            }
                        }
                    }
                    if isVerifyingKey {
                        Text("Checking key with TMDB…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if let tmdbKeyStatus {
                        Text(tmdbKeyStatus)
                            .font(.subheadline)
                            .foregroundStyle(tmdbKeyValid == true ? Color.green : Color.red)
                    }
                    Text("Get a free key at themoviedb.org → Settings → API. The key is stored in the Keychain on this device and is never put in the code. Only the last 4 characters are ever shown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if let tmdbCacheStatsText {
                        Text(tmdbCacheStatsText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Button("Clear TMDB cache") { showingClearCacheConfirm = true }
                    if let cacheClearMessage {
                        Text(cacheClearMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("TMDB cache")
                } footer: {
                    Text("Deletes the saved TMDB details, Where to watch, recommendations, trending, search results, and provider list. The next time a film is opened the app fetches them again. The TMDB API key, favourites, playlists, and resume positions are not touched.")
                }

                Section {
                    TextField("https://www.youtube.com/watch?v=…", text: $videoImportURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button(isImportingVideo ? "Importing…" : "Import") { importVideo() }
                        .disabled(videoImportURL.trimmingCharacters(in: .whitespaces).isEmpty || isImportingVideo)
                    if let videoImportMessage {
                        Text(videoImportMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if importedVideos.isEmpty {
                        Text("No videos imported yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(groupedImportedVideos, id: \.group) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(group.group)
                                        .font(.subheadline)
                                        .bold()
                                    Spacer()
                                    if group.playlistKey != nil {
                                        Button("Remove playlist") {
                                            removeImportedPlaylist(key: group.playlistKey!)
                                        }
                                        .font(.subheadline)
                                        .foregroundStyle(.red)
                                    }
                                }
                                ForEach(group.videos) { video in
                                    HStack(spacing: 8) {
                                        Text(video.platform.label).badgePill(.secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(video.title)
                                                .font(.subheadline)
                                                .lineLimit(2)
                                            if video.durationSec > 0 {
                                                Text(formatDuration(video.durationSec))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Button(role: .destructive) {
                                            modelContext.delete(video)
                                            try? modelContext.save()
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("YouTube & Vimeo")
                } footer: {
                    Text("Paste a YouTube or Vimeo link — a single video, a playlist, or a channel — and it joins On Demand in the YouTube & Vimeo rail. It plays in the native player, through the local proxy on this device. No sign-in. If YouTube won't give the native player a stream, a YouTube video falls back to YouTube's privacy-enhanced embed instead.")
                }

                Section("On Demand") {
                    Toggle("Hide titles with no playable source", isOn: $hideUnplayable)
                    Toggle("Hide WEBM-only titles", isOn: $hideWebmOnly)
                    Toggle("Show Featured today", isOn: $showFeatured)
                    Toggle("Show Continue Watching", isOn: $showContinueWatching)
                    Toggle("Show YouTube & Vimeo rail", isOn: $showImportedVideos)
                    Toggle("Show Trending rail", isOn: $showTrending)
                    Toggle("Show For you (suggestions) rail", isOn: $showSuggestions)
                    Toggle("Show Newly added to the library", isOn: $showNewlyAdded)
                    Toggle("Show Highest rated in the library", isOn: $showHighestRated)
                }

                Section {
                    Toggle("Show genre rails", isOn: $showGenreRails)
                    ForEach(VodFilmGenres.canonical, id: \.self) { genre in
                        Toggle("Show \(genre)", isOn: railShownBinding(raw: $hiddenGenreRailsRaw, id: genre))
                            .disabled(!showGenreRails)
                    }
                } header: {
                    Text("Genre rails")
                } footer: {
                    Text("One toggle per genre rail. The master hides every genre rail; one genre off hides just that rail. A genre with no titles yet shows nothing either way — its toggle still works once titles with that genre arrive.")
                }

                Section {
                    Toggle("Show TMDB curated rails (Popular, Top rated…)", isOn: $showCuratedRails)
                    ForEach(TmdbService.TmdbCuratedList.allCases, id: \.rawValue) { list in
                        Toggle("Show \(list.label)", isOn: railShownBinding(raw: $hiddenCuratedRailsRaw, id: list.rawValue))
                            .disabled(!showCuratedRails)
                    }
                } header: {
                    Text("TMDB curated rails")
                } footer: {
                    Text("One toggle per list. A list switched off is not fetched from TMDB at all. The movie lists show in Movies mode and the TV lists in TV mode — switch modes on the On Demand tab to see the other set.")
                }

                Section {
                    Toggle("Show decade rails", isOn: $showDecadeRails)
                    if decadesPresent.isEmpty {
                        Text("No decade has 4 titles yet — a decade earns a rail (and a toggle here) once 4 titles from it are in the library.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(decadesPresent, id: \.self) { decade in
                            Toggle("Show \(decade)", isOn: railShownBinding(raw: $hiddenDecadeRailsRaw, id: decade))
                                .disabled(!showDecadeRails)
                        }
                    }
                } header: {
                    Text("Decade rails")
                } footer: {
                    Text("One toggle per decade rail. The master hides every decade rail; one decade off hides just that rail. A decade with fewer than 4 titles has no rail to hide, so its toggle appears here once the library grows.")
                }

                Section("Film details") {
                    Toggle("Show TMDB details (synopsis, cast, rating)", isOn: $showTmdbDetails)
                    Toggle("Show Where to watch", isOn: $showWhereToWatch)
                }

                // Watch providers, sectioned by type — one real
                // section per type (Free, Ads, Subscription, Rent,
                // Buy, Other) instead of one flat list with bold
                // category rows. Each section keeps its own
                // per-provider toggles and its own All on/off, and
                // a provider with no type yet lands in Other.
                Group {
                    if !hasTmdbKey {
                        Section("Watch providers") {
                            Text("Add a TMDB API key in the TMDB API key section at the top of Settings to load the provider list. Providers you turn off never appear in film details.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if !directoryLoaded {
                        Section("Watch providers") {
                            ProgressView("Loading providers…")
                        }
                    } else if providerPrefs.isEmpty {
                        Section("Watch providers") {
                            Text(directoryError ?? "TMDB returned no providers.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(groupedProviders, id: \.category) { group in
                            Section {
                                ForEach(group.prefs) { pref in
                                    Toggle(pref.name, isOn: Binding(
                                        get: { pref.isEnabled },
                                        set: { pref.isEnabled = $0; try? modelContext.save()
                                            // A provider change clears the cached
                                            // per-title Where to watch rows, so a
                                            // switched-off provider's stale entries
                                            // do not keep showing.
                                            Task { _ = await TmdbService.invalidateForProviderChange(container: modelContext.container) }
                                        }
                                    ))
                                }
                            } header: {
                                HStack {
                                    Text(group.category.rawValue)
                                    Spacer()
                                    Button(group.prefs.allSatisfy(\.isEnabled) ? "All off" : "All on") {
                                        let turnOn = !group.prefs.allSatisfy(\.isEnabled)
                                        for pref in group.prefs { pref.isEnabled = turnOn }
                                        try? modelContext.save()
                                        Task { _ = await TmdbService.invalidateForProviderChange(container: modelContext.container) }
                                    }
                                    .font(.subheadline)
                                }
                            }
                        }
                    }
                }

                Section("Guide") {
                    Toggle("Favorites only", isOn: $favoritesOnly)
                    Toggle("Only guide data", isOn: $onlyGuideData)
                    Toggle("Show adult playlists", isOn: $adultVisible)
                    // The Guide's only country control lives
                    // here: the Guide reads this stored default
                    // (part of the active profile's settings) on
                    // every rebuild. "" is All countries, "xx" is
                    // channels with no country stored — the
                    // long-standing encoding (see
                    // GuideSettingsCountry).
                    Picker("Country", selection: $defaultGuideCountry) {
                        Text("All countries").tag("")
                        Text("Unknown").tag("xx")
                        ForEach(guideCountryCodes.filter { !$0.isEmpty }, id: \.self) { code in
                            Text(code.uppercased()).tag(code)
                        }
                    }
                }
                .task {
                    // Once: the codes change only when playlists
                    // do, and re-running this chunked light fetch
                    // on every Settings appearance is waste.
                    if guideCountryCodes.isEmpty {
                        guideCountryCodes = await GuideCatalog.countryCodes(in: modelContext.container)
                    }
                }

                // Recently Watched — the live channels played most
                // recently, newest first. It had no list anywhere:
                // the rows were written on play but never shown, so
                // there was no way to remove one. Swipe left on a
                // row (or long-press it) to remove just that
                // channel; Clear all asks first. Removing only
                // deletes the history row — the channel, its
                // playlist, and any favourite stay.
                Section {
                    if recentlyWatched.isEmpty {
                        Text("Nothing watched yet — channels you play will show up here, newest first.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(recentlyWatched) { row in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.name)
                                    Text(row.watchedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contextMenu {
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    RecentlyWatchedStore.remove(key: row.key, from: modelContext)
                                }
                            }
                        }
                        .onDelete(perform: deleteRecentlyWatched)
                        Button("Clear all", role: .destructive) {
                            showingClearRecentlyWatched = true
                        }
                    }
                } header: {
                    Text("Recently Watched")
                } footer: {
                    Text("Swipe left on a channel to remove it, or clear the whole list. Removing one only removes it from this list — the channel, its playlist, and your favourites stay.")
                }
                .confirmationDialog("Clear Recently Watched?", isPresented: $showingClearRecentlyWatched) {
                    Button("Clear all", role: .destructive) {
                        RecentlyWatchedStore.clearRecentlyWatched(from: modelContext)
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("Removes every channel from Recently Watched. The channels, their playlists, and your favourites stay.")
                }

                // Tools — the proxy log lives here. It was written
                // (ProxyLogView) but unreachable: Settings had no
                // Tools section and no link to it, while the player
                // error text already told users to check
                // "Settings → Tools". One tap from here now.
                Section {
                    NavigationLink {
                        ProxyLogView()
                    } label: {
                        Label("Proxy log", systemImage: "list.bullet.rectangle")
                    }
                } header: {
                    Text("Tools")
                } footer: {
                    Text("The last 50 requests the local proxy made — hosts and paths only, never full stream URLs or credentials. Copy the log to share it with Atlas.")
                }

                Section("About") {
                    Text("A private TV guide and player. It ships with no channels or films — you add your own playlists. Your playlists, favorites, and watch history stay on this device.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .task {
                await loadProviders()
                await refreshTmdbCacheStats()
            }
            .task(id: countsSignature) {
                await reloadCatalogCounts()
            }
            .confirmationDialog("Clear TMDB cache?", isPresented: $showingClearCacheConfirm, titleVisibility: .visible) {
                Button("Clear cache", role: .destructive) { Task { await clearTmdbCache() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes the saved TMDB details, Where to watch, recommendations, trending, search results, and provider list. The TMDB API key, favourites, playlists, and resume positions are not touched.")
            }
            .sheet(isPresented: $showingAddPlaylist) {
                AddPlaylistView(initialKind: addPlaylistKind)
            }
            .sheet(isPresented: Binding(
                get: { detailPlaylistSlug != nil },
                set: { if !$0 { detailPlaylistSlug = nil } }
            )) {
                if let slug = detailPlaylistSlug,
                   let playlist = playlists.first(where: { $0.slug == slug }) {
                    PlaylistDetailView(playlist: playlist, profile: activeProfile) {
                        detailPlaylistSlug = nil
                    }
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [UTType.json],
                allowsMultipleSelection: false
            ) { result in
                importConfig(result: result)
            }
            .sheet(isPresented: $showingExporter) {
                if let exportShareURL {
                    ActivityView(activityItems: [exportShareURL])
                }
            }
        }
    }

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    /// Save the pasted key to the Keychain, then ask TMDB whether
    /// it is accepted — a saved key is not proof of a working one
    /// (a pasted v4 read token, for example, saves fine and is
    /// then rejected with 401 on every request, which used to fail
    /// silently). On success the provider directory is reloaded,
    /// so saving a key after Settings first appeared still loads
    /// the providers without reopening Settings.
    private func saveTmdbKey() {
        KeychainHelper.tmdbAPIKey = tmdbKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        tmdbSavedLastFour = KeychainHelper.tmdbAPIKeyLastFour
        tmdbKeyInput = ""
        tmdbKeyValid = nil
        isVerifyingKey = true
        tmdbKeyStatus = "Checking key with TMDB…"
        Task {
            let error = await TmdbService.checkKey()
            isVerifyingKey = false
            if let error {
                tmdbKeyValid = false
                tmdbKeyStatus = error.localizedDescription
            } else {
                tmdbKeyValid = true
                tmdbKeyStatus = "TMDB accepted this key."
                directoryLoaded = false
                directoryError = nil
                await loadProviders()
            }
        }
    }

    /// Clear the TMDB cache and say how many rows went. Only
    /// TmdbCacheEntry rows are deleted — the API key (Keychain),
    /// favourites, playlists, and resume positions are untouched.
    /// The provider directory was part of the cache, so it is
    /// reloaded afterwards instead of sitting on a stale in-memory
    /// copy; the next film opened fetches its details fresh.
    private func clearTmdbCache() async {
        let count = await TmdbService.clearCache(container: modelContext.container)
        cacheClearMessage = count == 0
            ? "TMDB cache was already empty — nothing to clear."
            : "Cleared \(count) cached TMDB response\(count == 1 ? "" : "s"). Details and Where to watch will load fresh next time a film is opened."
        await refreshTmdbCacheStats()
        directoryLoaded = false
        directoryError = nil
        await loadProviders()
    }

    /// Load the read-only cache health line for the TMDB
    /// cache section: stored-response count plus the newest
    /// and oldest fetch stamps.
    private func refreshTmdbCacheStats() async {
        let stats = await TmdbService.cacheStats(container: modelContext.container)
        guard stats.count > 0, let newest = stats.newest, let oldest = stats.oldest else {
            tmdbCacheStatsText = "Cache is empty — nothing stored yet."
            return
        }
        let newestText = newest.formatted(date: .abbreviated, time: .shortened)
        let oldestText = oldest.formatted(date: .abbreviated, time: .shortened)
        tmdbCacheStatsText = "\(stats.count) cached response\(stats.count == 1 ? "" : "s") · newest \(newestText) · oldest \(oldestText)"
    }

    /// Load the TMDB provider directory (cached 7 days) and make sure
    /// every provider has a preference row, defaulting to on.
    private func loadProviders() async {
        guard hasTmdbKey, !directoryLoaded else { return }
        directoryLoaded = true
        let providers = await TmdbService.providerDirectory(container: modelContext.container)
        directoryProviders = providers
        if providers.isEmpty {
            directoryError = "Couldn't load providers from TMDB — check the key and try again later."
            return
        }
        for provider in providers where !providerPrefs.contains(where: { $0.providerId == provider.providerId }) {
            modelContext.insert(WatchProviderPref(providerId: provider.providerId, name: provider.providerName))
        }
        try? modelContext.save()
    }

    /// Imported videos grouped for the manager: one group per
    /// playlist (with its playlistKey, so the whole playlist can be
    /// removed at once), plus one group for single videos.
    private var groupedImportedVideos: [(group: String, playlistKey: String?, videos: [ImportedVideo])] {
        let grouped = Dictionary(grouping: importedVideos, by: \.groupTitle)
        return grouped
            .map { (group: $0.key, playlistKey: $0.value.first?.playlistKey.isEmpty == true ? nil : $0.value.first?.playlistKey, videos: $0.value.sorted { $0.importedAt < $1.importedAt }) }
            .sorted { $0.group < $1.group }
    }

    /// Import the pasted YouTube / Vimeo URL. Metadata comes from
    /// the platforms' public oEmbed endpoints and playlist pages —
    /// no API key, no sign-in. A failure is reported plainly.
    private func importVideo() {
        let pasted = videoImportURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else { return }
        isImportingVideo = true
        videoImportMessage = nil
        Task {
            do {
                let result = try await ImportedVideoService.importURL(pasted, context: modelContext)
                isImportingVideo = false
                if result.added == 0 {
                    videoImportMessage = result.found == 0
                        ? "Nothing to import."
                        : "Already imported — nothing new was added."
                } else if !result.playlistTitle.isEmpty {
                    videoImportMessage = "Imported \(result.added) video\(result.added == 1 ? "" : "s") from “\(result.playlistTitle)”."
                } else {
                    videoImportMessage = "Imported \(result.added) video\(result.added == 1 ? "" : "s")."
                }
                videoImportURL = ""
            } catch {
                isImportingVideo = false
                videoImportMessage = error.localizedDescription
            }
        }
    }

    /// Remove every video imported from one YouTube playlist at once.
    private func removeImportedPlaylist(key: String) {
        for video in importedVideos where video.playlistKey == key {
            modelContext.delete(video)
        }
        try? modelContext.save()
    }

    /// Add a profile starting as a copy of the settings on screen
    /// now — including which sources are switched on — and switch
    /// to it.
    private func addProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let profile = ViewingProfile(
            name: name,
            settings: ProfileStore.snapshotCurrentSettings(preserving: activeProfile))
        modelContext.insert(profile)
        try? modelContext.save()
        newProfileName = ""
        ProfileStore.switchProfile(to: profile, profiles: profiles + [profile], context: modelContext)
    }

    /// Rename the active profile.
    private func renameProfile() {
        let name = renameName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let profile = activeProfile else { return }
        profile.name = name
        try? modelContext.save()
        renameName = ""
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    /// Delete the active profile (never the last one — the button
    /// is hidden then). The oldest remaining profile becomes
    /// active and its settings are applied.
    private func deleteActiveProfile() {
        guard let profile = activeProfile else { return }
        ProfileStore.deleteProfile(profile, profiles: profiles, context: modelContext)
    }

    /// Drop the given playlists and their stored channels / film
    /// sources with them. A film that keeps a source from another
    /// playlist survives.
    private func deletePlaylists(_ playlistsToDelete: [UserPlaylist]) {
        for playlist in playlistsToDelete {
            // Checkpoint 2: drop the playlist's stored channels with it.
            PlaylistLoader.deleteChannels(for: playlist.slug, context: modelContext)
            // Checkpoint 4: drop the playlist's film sources with it.
            // A film that keeps a source from another playlist survives.
            PlaylistLoader.deleteFilms(for: playlist.slug, context: modelContext)
            // Authenticated endpoints: the playlist's Keychain secret
            // goes with it — a deleted playlist leaves no credentials
            // behind on the device.
            KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
            modelContext.delete(playlist)
        }
        try? modelContext.save()
    }

    /// Swipe-to-delete in the Recently Watched section: the
    /// offsets are into recentlyWatched, not the full list.
    /// Only the history row (and a resume row with the same key,
    /// if one ever exists) is deleted — never the channel, its
    /// playlist, or a favourite.
    private func deleteRecentlyWatched(at offsets: IndexSet) {
        for index in offsets {
            RecentlyWatchedStore.remove(key: recentlyWatched[index].key, from: modelContext)
        }
    }

    /// Swipe-to-delete in the Live TV playlists section: the offsets
    /// are into livePlaylists, not the full list.
    private func deleteLivePlaylists(at offsets: IndexSet) {
        deletePlaylists(offsets.map { livePlaylists[$0] })
    }

    /// Swipe-to-delete in the On Demand sources section: the offsets
    /// are into vodPlaylists, not the full list.
    private func deleteVodPlaylists(at offsets: IndexSet) {
        deletePlaylists(offsets.map { vodPlaylists[$0] })
    }

    /// Swipe-to-delete for an Archive / API On Demand source: its
    /// stored titles go with it, the same way deleting a VOD
    /// playlist drops its films. A film that keeps a source from
    /// another source survives.
    private func deleteArchiveSource(_ source: OnDemandSource) {
        PlaylistLoader.deleteFilms(for: source.id, context: modelContext)
        modelContext.delete(source)
    }

    /// Swipe-to-delete in the Archive collections section: the
    /// offsets are into archiveCollections, not the full list.
    private func deleteArchiveCollectionSources(at offsets: IndexSet) {
        for source in offsets.map({ archiveCollections[$0] }) {
            deleteArchiveSource(source)
        }
        try? modelContext.save()
    }

    /// Swipe-to-delete in the API sources section: the offsets
    /// are into apiSources, not the full list.
    private func deleteApiSources(at offsets: IndexSet) {
        for source in offsets.map({ apiSources[$0] }) {
            deleteArchiveSource(source)
        }
        try? modelContext.save()
    }

    /// Swipe-to-delete in the Other sources section: the offsets
    /// are into otherArchiveSources, not the full list.
    private func deleteOtherArchiveSources(at offsets: IndexSet) {
        for source in offsets.map({ otherArchiveSources[$0] }) {
            deleteArchiveSource(source)
        }
        try? modelContext.save()
    }

    private func importConfig(result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let url = urls.first else { return }
            guard url.startAccessingSecurityScopedResource() else {
                importMessage = "Couldn't open that file."
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(WebConfigFile.self, from: data)
            var added = 0
            var authImported = 0
            for entry in config.playlists {
                let slug = entry.id.isEmpty ? UUID().uuidString : entry.id
                guard !playlists.contains(where: { $0.slug == slug }) else { continue }
                let playlist = UserPlaylist(
                    slug: slug,
                    name: entry.name,
                    url: entry.url,
                    kind: PlaylistKind(rawValue: entry.kind ?? "live") ?? .live,
                    isEnabled: entry.enabled ?? true,
                    country: entry.country ?? "",
                    category: entry.category ?? "",
                    epgURL: entry.epgUrl ?? "",
                    epgLabel: entry.epgLabel ?? ""
                )
                modelContext.insert(playlist)
                added += 1
                // Authenticated endpoints: an `auth` block in the
                // config file is plain text there — move its secret
                // to the Keychain on import and keep only the kind
                // and username on the playlist. An unknown kind, or
                // a kind with no secret, imports without auth.
                if let auth = entry.auth {
                    let kind = PlaylistAuthKind(rawValue: auth.kind?.lowercased() ?? "") ?? .none
                    let secret = kind == .basic ? auth.password : auth.token
                    if kind != .none, let secret, !secret.isEmpty {
                        playlist.authKind = kind
                        playlist.authUsername = auth.username ?? ""
                        KeychainHelper.setPlaylistSecret(secret, forSlug: slug)
                        authImported += 1
                    }
                }
            }
            // The config's `onDemandSources` (version 2): the
            // `m3u` entries are the VOD playlists imported above,
            // so only the Archive / API entries become
            // OnDemandSource rows. A re-import refreshes the
            // config's fields but never clobbers the user's own
            // toggle or load state, and an unknown `type` is
            // skipped rather than stored.
            var sourcesAdded = 0
            var sourcesUpdated = 0
            for entry in config.onDemandSources ?? [] {
                guard let type = OnDemandSourceType(rawValue: entry.type),
                      type != .m3u
                else { continue }
                if let existing = archiveSources.first(where: { $0.id == entry.id }) {
                    existing.typeRaw = type.rawValue
                    existing.name = entry.name
                    existing.mediaType = entry.mediaType ?? "movies"
                    existing.licenseFilter = entry.licenseFilter ?? "none"
                    existing.licenseFilterQuery = entry.licenseFilterQuery
                    existing.notes = entry.notes ?? ""
                    existing.collection = entry.collection
                    existing.kind = entry.kind
                    existing.apiBaseUrl = entry.apiBaseUrl
                    existing.setSeedQueries(entry.seedQueries ?? [])
                    sourcesUpdated += 1
                } else {
                    modelContext.insert(OnDemandSource(
                        id: entry.id,
                        type: type,
                        name: entry.name,
                        isEnabled: entry.enabled ?? true,
                        mediaType: entry.mediaType ?? "movies",
                        licenseFilter: entry.licenseFilter ?? "none",
                        licenseFilterQuery: entry.licenseFilterQuery,
                        notes: entry.notes ?? "",
                        collection: entry.collection,
                        kind: entry.kind,
                        apiBaseUrl: entry.apiBaseUrl,
                        seedQueries: entry.seedQueries ?? []
                    ))
                    sourcesAdded += 1
                }
            }
            try? modelContext.save()
            var parts: [String] = []
            if added > 0 {
                parts.append("\(added) playlist\(added == 1 ? "" : "s")")
            }
            if authImported > 0 {
                parts.append("\(authImported) with credentials moved to the Keychain — delete the config file from this phone")
            }
            if sourcesAdded > 0 {
                parts.append("\(sourcesAdded) On Demand source\(sourcesAdded == 1 ? "" : "s")")
            }
            if sourcesUpdated > 0 {
                parts.append("updated \(sourcesUpdated) On Demand source\(sourcesUpdated == 1 ? "" : "s")")
            }
            importMessage = parts.isEmpty
                ? "Nothing new to import — those playlists are already added."
                : "Imported \(parts.joined(separator: ", "))."
            if (config.onDemandSources ?? []).isEmpty {
                importMessage = (importMessage ?? "")
                    + " This config file has no On Demand sources in it — the web app's Archive and NASA sources are listed under “Not imported yet” below, with Add buttons."
            }
        } catch {
            importMessage = "Couldn't import that file: \(error.localizedDescription)"
        }
    }

    /// Build the config file and open the share sheet for it (see
    /// ConfigExporter). The message says plainly what went into
    /// the file and what was deliberately left out, so the export
    /// never looks like a backup that restores everything: a
    /// re-import restores the playlists and source toggles, but
    /// sign-ins must be typed again, and the TMDB key, favourites
    /// and resume positions stay on this phone.
    private func exportConfig() {
        let result = ConfigExporter.build(
            playlists: playlists, sources: archiveSources, profile: activeProfile)
        guard result.playlistCount > 0 || result.sourceCount > 0 else {
            exportMessage = "Nothing to export yet — add a playlist or import a config file first."
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playlists.json")
        do {
            try result.data.write(to: url, options: .atomic)
        } catch {
            exportMessage = "Couldn't write the export file: \(error.localizedDescription)"
            return
        }
        exportShareURL = url
        var message = "Exported \(result.playlistCount) playlist\(result.playlistCount == 1 ? "" : "s")"
        message += " and \(result.sourceCount) On Demand source\(result.sourceCount == 1 ? "" : "s")"
        message += " to playlists.json — save it to Files or copy it, then import it on a clean install to restore them."
        if result.authFlaggedCount > 0 {
            message += " \(result.authFlaggedCount) playlist\(result.authFlaggedCount == 1 ? "" : "s") need\(result.authFlaggedCount == 1 ? "s" : "") a sign-in re-entered after re-importing."
        }
        message += " Left out on purpose: sign-in passwords and tokens, the TMDB key, favourites, and resume positions."
        exportMessage = message
        showingExporter = true
    }
}

/// One playlist's details: on/off, sign-in state, and the VPN-only
/// toggle. Opened from the info button on a playlist row in
/// Settings (Live TV playlists or On Demand sources). Sign-in can
/// be changed here:
/// pick a kind, type the new secret, Save — leaving the secret
/// blank keeps the saved one.
struct PlaylistDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    let playlist: UserPlaylist
    /// The active profile, for the Enabled toggle: the toggle
    /// writes the profile's per-source map, never the playlist row.
    let profile: ViewingProfile?
    /// Called after a delete, so Settings closes the sheet.
    let onDeleted: () -> Void

    @StateObject private var vpnMonitor = VpnMonitor.shared
    @State private var editAuthKind: PlaylistAuthKind
    @State private var editAuthUsername: String
    @State private var editAuthSecret: String = ""
    @State private var authMessage: String?
    @State private var authIsError: Bool = false

    init(playlist: UserPlaylist, profile: ViewingProfile? = nil, onDeleted: @escaping () -> Void) {
        self.playlist = playlist
        self.profile = profile
        self.onDeleted = onDeleted
        _editAuthKind = State(initialValue: playlist.authKind)
        _editAuthUsername = State(initialValue: playlist.authUsername)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Type", value: playlist.kind.label)
                    Toggle("Enabled", isOn: Binding(
                        get: { ProfileStore.isPlaylistEnabled(playlist, profile: profile) },
                        set: { newValue in
                            if let profile {
                                ProfileStore.setPlaylistEnabled(newValue, for: playlist, profile: profile, context: modelContext)
                            } else {
                                playlist.isEnabled = newValue
                                try? modelContext.save()
                            }
                            Task { _ = await TmdbService.invalidateForSourceChange(container: modelContext.container) }
                        }
                    ))
                    if let error = playlist.lastFetchError {
                        Text("Last load failed: \(error)")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    } else if let fetched = playlist.lastFetchedAt {
                        Text("Last loaded \(fetched, style: .relative) ago")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Sign-in") {
                    if let bareURL = URL(string: playlist.url), XtreamURL.isBareServer(bareURL) {
                        if playlist.authKind == .basic {
                            Text("This playlist is an Xtream server address — the app fetches get.php from this server with the sign-in below. No get.php needed in the address.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("This playlist is an Xtream server address, not a playlist — a username and password are needed before it can be fetched. Pick Basic sign-in below.")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    if playlist.authKind != .none {
                        Text("Sign-in saved: \(playlist.authKind.label)\(playlist.authUsername.isEmpty ? "" : " as \(playlist.authUsername)")")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if !playlist.hasAuthSecret {
                            Text("The secret for this sign-in is missing — save it again below.")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    Picker("Sign-in", selection: $editAuthKind) {
                        ForEach(PlaylistAuthKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    if editAuthKind == .basic {
                        TextField("Username", text: $editAuthUsername)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField(playlist.hasAuthSecret && editAuthKind == playlist.authKind
                                    ? "New password (leave blank to keep the saved one)"
                                    : "Password", text: $editAuthSecret)
                            .textContentType(.password)
                    } else if editAuthKind == .bearer {
                        SecureField(playlist.hasAuthSecret && editAuthKind == playlist.authKind
                                    ? "New token (leave blank to keep the saved one)"
                                    : "Bearer token", text: $editAuthSecret)
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Button("Save sign-in") { saveAuth() }
                        .disabled(!authDirty)
                    if let authMessage {
                        Text(authMessage)
                            .font(.subheadline)
                            .foregroundStyle(authIsError ? Color.red : Color.secondary)
                    }
                    Text("The password or token is in the Keychain on this device — it is never shown, never stored with the playlist, and never synced. Saving “No sign-in” removes the saved secret.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("VPN") {
                    Toggle("Only when VPN is connected", isOn: Binding(
                        get: { playlist.vpnOnly },
                        set: { playlist.vpnOnly = $0; try? modelContext.save(); ICloudSettingsSync.shared.pushSoon() }
                    ))
                    Text(vpnMonitor.vpnState == .managedVpn
                         ? "A managed VPN is detected (\(vpnMonitor.detectedInterfaces.isEmpty ? vpnMonitor.managedConfigNames.joined(separator: ", ") : vpnMonitor.detectedInterfaces.joined(separator: ", "))), so this source can play while the toggle is on."
                         : vpnMonitor.isPrivateRelayOnly
                         ? "Only Apple Private Relay is detected — that is not a managed VPN, so while this is on the source is shown locked and cannot play. Private Relay brings up tunnel interfaces but does not tunnel the device's traffic."
                         : "No managed VPN is detected right now, so while this is on the source is shown locked and cannot play. Detection is a best-effort distinction — iOS has no API that reports whether any VPN is connected, and a VPN that sets neither scoped proxy settings nor a tunnel IPv4 address reads as Private Relay only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button("Delete playlist", role: .destructive) {
                        PlaylistLoader.deleteChannels(for: playlist.slug, context: modelContext)
                        PlaylistLoader.deleteFilms(for: playlist.slug, context: modelContext)
                        KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
                        modelContext.delete(playlist)
                        try? modelContext.save()
                        onDeleted()
                        dismiss()
                    }
                }
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// True when the sign-in form differs from the saved state.
    private var authDirty: Bool {
        editAuthKind != playlist.authKind
            || editAuthUsername.trimmingCharacters(in: .whitespaces) != playlist.authUsername
            || !editAuthSecret.isEmpty
    }

    /// Save the sign-in form. Saving “No sign-in” removes the saved
    /// secret. A new kind, or a kind with no secret saved yet, needs
    /// a secret typed in; leaving the field blank keeps the saved
    /// one. Saving re-fetches the playlist immediately: the stored
    /// channels/films carry the Authorization header baked in at
    /// parse time, so without a re-fetch they would keep playing
    /// with the old (or no) password and answer 403 until the next
    /// Guide refresh. A failed re-fetch is reported plainly — the
    /// sign-in itself is still saved.
    private func saveAuth() {
        let username = editAuthUsername.trimmingCharacters(in: .whitespaces)
        let secret = editAuthSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if editAuthKind == .none {
            KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
            playlist.authKind = .none
            playlist.authUsername = ""
            try? modelContext.save()
            authIsError = false
            authMessage = "Sign-in removed — refreshing playlist…"
            refreshPlaylistAfterAuthChange()
            return
        }
        let keepingSecret = secret.isEmpty && playlist.hasAuthSecret && editAuthKind == playlist.authKind
        guard keepingSecret || !secret.isEmpty else {
            authIsError = true
            authMessage = editAuthKind == .basic
                ? "Add the password, or set Sign-in back to “No sign-in”."
                : "Add the token, or set Sign-in back to “No sign-in”."
            return
        }
        playlist.authKind = editAuthKind
        playlist.authUsername = username
        if !secret.isEmpty {
            KeychainHelper.setPlaylistSecret(secret, forSlug: playlist.slug)
        }
        editAuthSecret = ""
        try? modelContext.save()
        authIsError = false
        authMessage = "Sign-in saved — refreshing playlist…"
        refreshPlaylistAfterAuthChange()
    }

    /// Re-fetch the playlist now that its sign-in changed, so the
    /// stored channels/films are re-baked with the new credentials
    /// instead of playing with the old ones until the next refresh.
    private func refreshPlaylistAfterAuthChange() {
        let playlist = playlist
        let context = modelContext
        Task {
            do {
                let report = try await PlaylistLoader.refreshReporting(playlist, context: context)
                await MainActor.run {
                    authIsError = false
                    authMessage = "Sign-in saved — playlist refreshed (\(report.summary))."
                }
            } catch {
                await MainActor.run {
                    authIsError = true
                    authMessage = "Sign-in saved, but the playlist could not be refreshed: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// Add Playlist sheet: paste a name and a URL. The URL is validated —
/// it must answer HTTP 200 with a real #EXTM3U playlist — before the
/// playlist is saved, the same rule the web app's Add Playlist uses.
/// Opened with `initialKind` preset: .vod from Settings → On Demand
/// sources ("Add VOD playlist"), .live from the live list.
struct AddPlaylistView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var urlString: String = ""
    @State private var kind: PlaylistKind
    /// Optional sign-in for this endpoint. The secret is saved to
    /// the Keychain only after the URL validates with it — a wrong
    /// password never gets stored.
    @State private var authKind: PlaylistAuthKind = .none
    @State private var authUsername: String = ""
    @State private var authSecret: String = ""
    /// "Only when VPN is connected" for this playlist (default off).
    @State private var vpnOnly: Bool = false
    @State private var isValidating: Bool = false
    @State private var errorMessage: String?
    @State private var successMessage: String?

    init(initialKind: PlaylistKind = .live) {
        _kind = State(initialValue: initialKind)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Playlist URL (.m3u or .m3u8)", text: $urlString)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if let xtreamURL = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
                   XtreamURL.isXtream(xtreamURL), XtreamURL.hasQueryCredentials(xtreamURL) {
                    Text("This Xtream URL already carries its username and password — a separate sign-in below is not needed and will be ignored.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let bareURL = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
                   XtreamURL.isBareServer(bareURL) {
                    if authKind == .basic {
                        Text("This is an Xtream server address, not a playlist — with the username and password below, the app will fetch get.php from this server (…/get.php?username=…&password=…&type=m3u_plus&output=m3u8). No get.php needed in the address.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This is an Xtream server address, not a playlist — a username and password are needed. Pick Basic sign-in below and the app will fetch get.php from this server with them.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Picker("Type", selection: $kind) {
                    ForEach(PlaylistKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                if kind == .both {
                    Text("Live + On Demand: direct video files in this playlist become films; HLS streams and other entries become channels. .m3u8 entries are always channels — put a VOD HLS file in a pure On Demand playlist instead.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Sign-in (optional)") {
                    Picker("Sign-in", selection: $authKind) {
                        ForEach(PlaylistAuthKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    if authKind == .basic {
                        TextField("Username", text: $authUsername)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("Password", text: $authSecret)
                            .textContentType(.password)
                    } else if authKind == .bearer {
                        SecureField("Bearer token (or a full “Scheme value” header)", text: $authSecret)
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Text("The password or token is saved in the Keychain on this device — never in the playlist, never shown again. The local proxy sends it when fetching this playlist and its streams.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("VPN") {
                    Toggle("Only when VPN is connected", isOn: $vpnOnly)
                    Text("When on, this source is shown locked and cannot play unless a VPN is detected. Detection is a heuristic — iOS has no API that reports whether any VPN is connected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if let successMessage {
                    Text(successMessage).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(kind == .vod ? "Add On Demand playlist" : "Add Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { addPlaylist() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || urlString.trimmingCharacters(in: .whitespaces).isEmpty
                                  || isValidating)
                }
            }
        }
    }

    private func addPlaylist() {
        isValidating = true
        errorMessage = nil
        successMessage = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUsername = authUsername.trimmingCharacters(in: .whitespaces)
        let secret = authSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        // An Xtream URL that already carries its username and
        // password in the address needs no separate sign-in: the
        // fetch authenticates from the query and ignores a Basic
        // header, so a typed sign-in here would be stored and never
        // used. Treat it as no sign-in.
        let xtreamHasCredentials = URL(string: trimmedURL).map {
            XtreamURL.isXtream($0) && XtreamURL.hasQueryCredentials($0)
        } ?? false
        let effectiveAuthKind = xtreamHasCredentials ? PlaylistAuthKind.none : authKind
        // Auth is all or nothing: a kind with no secret to send
        // would validate as a public playlist and then fail on
        // every refresh, so say so now.
        if effectiveAuthKind != .none, secret.isEmpty {
            isValidating = false
            errorMessage = effectiveAuthKind == .basic
                ? "Add the password for this sign-in, or set Sign-in back to “No sign-in”."
                : "Add the token for this sign-in, or set Sign-in back to “No sign-in”."
            return
        }
        let authorization = KeychainHelper.authorizationHeader(
            kind: effectiveAuthKind, username: trimmedUsername, secret: secret.isEmpty ? nil : secret)
        Task {
            do {
                let entries = try await M3UValidator.validate(urlString: trimmedURL, authorization: authorization)
                let playlist = UserPlaylist(
                    slug: "user-\(UUID().uuidString)",
                    name: trimmedName,
                    url: trimmedURL,
                    kind: kind,
                    authKind: effectiveAuthKind,
                    authUsername: xtreamHasCredentials ? "" : trimmedUsername,
                    vpnOnly: vpnOnly
                )
                modelContext.insert(playlist)
                try modelContext.save()
                // The new playlist's VPN-only flag is part of what syncs.
                ICloudSettingsSync.shared.pushSoon()
                if effectiveAuthKind != .none {
                    KeychainHelper.setPlaylistSecret(secret, forSlug: playlist.slug)
                }
                isValidating = false
                successMessage = "Added “\(trimmedName)” — \(entries) entries."
                // Close shortly after success so the user sees the confirmation.
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            } catch {
                isValidating = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

#Preview {
    SettingsView()
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self, ViewingProfile.self], inMemory: true)
}

#endif // os(iOS)
