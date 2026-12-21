// SettingsViewV2.swift
//
// Settings on the v2 store — Milestone 6 of the rebuild
// (docs/REBUILD.md B.7): v1 SettingsView's management
// surface carried onto PlaylistV2 / OnDemandSourceV2 /
// ViewingProfileV2, with the Dec 8 lessons applied:
//
//   - Counts come from FilmCatalogService (B.7), awaited
//     in a .task(id:) keyed by the counts signature and
//     held in @State. No @Query over the film catalog, no
//     sourcesJSON decode, nothing catalog-scale in a body
//     getter — A.3's 29.8s Settings freeze was exactly
//     that, in this view.
//   - Row subtitles and the combined on/off state are
//     SettingsViewLogicV2's pure functions over held
//     values; load state reads the SHARED GuideLoadCenter
//     (the preload holder's, when the host provides one)
//     through the same snapshots the Guide reads.
//   - Deleting a source runs the catalog cascade in
//     SourceAdminService (an actor), never on this view's
//     context; the row and the Keychain secret are the
//     view's user-scale half (B.3.3).
//   - Profiles are ProfileStoreV2's; config import /
//     export are ConfigTransferV2's.
//
// Sections v1 showed that belong to later milestones are
// NOT here (the M6 doc amendment records the assignment):
// the proxy log (M7). The Sync section IS here as of
// M10: the iCloud sync engine's payload was ported to
// the v2 rows (the M6 amendment's assignment), so the
// section below reads the same engine state v1's did.
// The
// TMDB API KEY section IS here: the key is Keychain-only
// and store-independent, and M9's surfaces need it set.
// M9's steps added the WATCH PROVIDERS sections
// (directory ∪ preferences, grouped by last-seen type),
// the key check's rewire to TmdbServiceV2, the TMDB
// CACHE section, and the YOUTUBE & VIMEO import section
// (M9e).
//
// M11d — THE REDESIGN (Eric, Dec 10, 2026: "The settings
// just 1 long disorganized list of options"). This view
// no longer opens to every section in one scroll. The
// root is the five sections of SettingsOrganizationV2 —
// Sources / Profile / Playback / Data / About, the same
// organization and names as the TV — each with its
// at-a-glance status, each its own screen, and
// sub-screens wherever a section would get long again
// (hidden rails per family, watch providers per
// category, samples, imported videos, one source's
// detail). The sections below are the SAME sections,
// behaviour for behaviour — the inventory in
// SettingsOrganizationV2 is the checklist that nothing
// was dropped in the move; what changed is where each
// one sits and that everyday rows come first with
// destructive actions at the bottom of their own
// screen. New here, because the organization exposed
// the gaps: a Local only control (the stored setting
// had a filter clause and no switch anywhere), config
// import from a URL beside the file picker, the proxy
// log the error copy always promised, and a storage
// line.

#if os(iOS)
import Combine
import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import UIKit

/// Settings' v2 plumbing, owned by the shell view: the
/// catalog / guide services, the load centre + runner
/// (the preload holder's shared pair when the host
/// provides one), the dedupe the load-missing flow runs
/// after a film load, the Archive loader, and (M9) a
/// TMDB service over the same container — the M9a
/// shape: each surface's service instance reads and
/// writes the one cache store through SwiftData.
@MainActor
final class SettingsServicesV2: ObservableObject {
    let catalog: FilmCatalogService
    let guideCatalog: GuideCatalogService
    let tmdb: TmdbServiceV2
    /// The imported-video store service (M9e): imports
    /// and removals run on its own context.
    let imports: ImportedVideoImportService
    /// The playback service the imported-video player
    /// sheet reads/writes resume through (M9e).
    let playbackService: PlaybackService
    let center: GuideLoadCenter
    let runner: GuideLoadRunner
    let dedupe: DedupeService
    let archive: ArchiveSourceService
    let admin: SourceAdminService
    let preload: AppPreloadV2?

    init(container: ModelContainer, preload: AppPreloadV2?) {
        self.preload = preload
        catalog = FilmCatalogService(container: container)
        guideCatalog = GuideCatalogService(container: container)
        tmdb = TmdbServiceV2(container: container)
        imports = ImportedVideoImportService(container: container)
        playbackService = PlaybackService(container: container)
        archive = ArchiveSourceService(container: container)
        admin = SourceAdminService(container: container)
        if let preload {
            center = preload.loadCenter
            runner = preload.loadRunner
            dedupe = preload.dedupeService
        } else {
            let center = GuideLoadCenter()
            self.center = center
            runner = GuideLoadRunner(container: container, center: center)
            dedupe = DedupeService(container: container)
        }
    }
}

/// The shell: builds the services from the injected (v2)
/// container on first appearance, then hands over to the
/// content view.
struct SettingsViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @State private var services: SettingsServicesV2?

    /// The host's preload holder (M5/M6 entry wiring):
    /// shared load plumbing with the Guide and On Demand.
    var preload: AppPreloadV2? = nil

    var body: some View {
        // Whole tab behind the parent PIN in a kids
        // profile (ParentGatedSettingsV2, Dec 11, 2026).
        ParentGatedSettingsV2 {
            Group {
                if let services {
                    SettingsContentViewV2(services: services)
                } else {
                    ProgressView()
                }
            }
        }
        .task {
            if services == nil {
                services = SettingsServicesV2(
                    container: modelContext.container, preload: preload)
            }
        }
    }
}

struct SettingsContentViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse) private var allRecentlyWatched: [RecentlyWatchedV2]
    private var recentlyWatched: [RecentlyWatchedV2] {
        allRecentlyWatched.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    @Query(sort: \ImportedVideoV2.importedAt) private var importedVideos: [ImportedVideoV2]
    @Query(sort: \ResumePositionV2.updatedAt, order: .reverse) private var allResumeRows: [ResumePositionV2]
    private var resumeRows: [ResumePositionV2] {
        allResumeRows.filter { $0.profileId == HistoryProfileV2.currentId() }
    }

    @ObservedObject var center: GuideLoadCenter
    @ObservedObject var runner: GuideLoadRunner
    private let services: SettingsServicesV2

    init(services: SettingsServicesV2) {
        self.services = services
        _center = ObservedObject(wrappedValue: services.center)
        _runner = ObservedObject(wrappedValue: services.runner)
    }

    /// Per-source title counts + decades, from
    /// FilmCatalogService, cached here. Nil until the
    /// first pass lands: unknown counts render as
    /// "counting", never as a wrong zero.
    @State private var catalogCounts: FilmCatalogCounts?
    /// Stored channels per playlist (indexed COUNTs) —
    /// the other half of committed reality, beside the
    /// title counts. Nil until counted.
    @State private var channelCountsBySlug: [String: Int]?
    @State private var showingAddPlaylist = false
    @State private var addPlaylistKind: PlaylistKind = .live
    @State private var showingImporter = false
    @State private var importMessage: String?
    @State private var exportShareURL: URL?
    @State private var showingExporter = false
    @State private var exportMessage: String?
    @StateObject private var vpnMonitor = VpnMonitor.shared
    @StateObject private var icloudSync = ICloudSettingsSync.shared
    private static let vpnLastCheckedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none
        return formatter
    }()
    /// Slug of the playlist whose detail sheet is open.
    @State private var detailPlaylistSlug: String?
    /// Swipe-to-remove confirmation targets (Eric, Dec 10:
    /// "so I don't have to keep clicking into the menu").
    /// The swipe NEVER deletes directly — the old onDelete
    /// did, unconfirmed, which at a 1.2M-entry catalog is
    /// one gesture from a very long reload. Same dialog
    /// wording and same cascade as the detail screens.
    @State private var pendingRemovalSlug: String?
    @State private var pendingRemovalSourceId: String?
    @State private var sourceRemovalMessage: String?
    @State private var detailSourceId: String?
    @State private var showingClearRecentlyWatched = false
    @State private var showingClearContinueWatching = false
    @State private var showingAddProfile = false
    @State private var overrideKid: ViewingProfileV2?
    @State private var showingPinSetup = false
    @State private var parentPinCurrentEntry = ""
    @State private var parentPinRecovered = false
    @State private var pinSetupEntry = ""
    @State private var showingProfilePin = false
    @State private var currentPinEntry = ""
    @State private var replacementPin = ""
    @State private var profilePinMessage: String?
    @State private var newProfileName = ""
    @State private var showingRenameProfile = false
    @State private var renameName = ""
    @State private var showingDeleteProfile = false
    @State private var deletePinEntry = ""
    @State private var deletePinAttempts = 0
    @State private var deletePinPausedUntil: Date?

    @State private var isLoadingMissingTitles = false
    @State private var loadMissingMessage: String?
    /// The Load sample sources button's answer (the
    /// per-sample result's one line), in the same idiom
    /// as the import/export messages below.
    @State private var sampleSeedMessage: String?
    @State private var isSeedingSamples = false

    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    /// Config-from-a-URL state (M11d) and the held
    /// root-status values: store size and proxy-log
    /// count, read at load boundaries, never in body.
    @State private var configURLText = ""
    @State private var isImportingConfigURL = false
    @State private var configURLMessage: String?
    @State private var storageBytes: Int64?
    @State private var proxyEntryCount = 0
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
    @AppStorage(AppSettingsKey.hideAdultInRecentlyWatched) private var hideAdultInRecentlyWatched: Bool = true
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeProfileKind: String = "standard"
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry: String = ""
    /// Country codes present in the store, for the Guide
    /// section's Country picker — from ONE GuideCatalog
    /// scan's byproducts (M3's scope note assigned the
    /// store-wide country list a home in M6), held in
    /// @State, never a view-side channel pass.
    @State private var guideCountryCodes: [String] = []
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true
    @AppStorage(AppSettingsKey.showTrending) private var showTrending: Bool = true
    @AppStorage(AppSettingsKey.showSuggestions) private var showSuggestions: Bool = true
    @AppStorage(AppSettingsKey.showFeatured) private var showFeatured: Bool = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails: Bool = true
    @AppStorage(AppSettingsKey.showContinueWatching) private var showContinueWatching: Bool = true
    @AppStorage(AppSettingsKey.showImportedVideos) private var showImportedVideos: Bool = true
    @AppStorage(AppSettingsKey.showNewlyAdded) private var showNewlyAdded: Bool = true
    @AppStorage(AppSettingsKey.showHighestRated) private var showHighestRated: Bool = true
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails: Bool = true
    @AppStorage(AppSettingsKey.hiddenGenreRails) private var hiddenGenreRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenDecadeRails) private var hiddenDecadeRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenCuratedRails) private var hiddenCuratedRailsRaw: String = ""

    @State private var tmdbKeyInput: String = ""
    @State private var tmdbSavedLastFour: String? = KeychainHelper.tmdbAPIKeyLastFour
    @State private var tmdbKeyStatus: String?
    @State private var tmdbKeyValid: Bool?
    @State private var isVerifyingKey = false

    /// The Watch providers sections' held values (M9):
    /// the TMDB directory and the recorded preferences,
    /// loaded once by loadWatchProviders(); the groups
    /// are recomputed from those two held values only
    /// when one of them changes (a load, a toggle) —
    /// body renders the cache, never the computation.
    @State private var providerDirectory: [TmdbProviderV2] = []
    @State private var providerPrefs: [Int: ProviderPrefStateV2] = [:]
    @State private var providerGroups: [SettingsViewLogicV2.ProviderToggleGroupV2] = []
    @State private var providersLoaded = false
    @State private var providersError: String?

    /// The TMDB cache section's held stats (M9e),
    /// refreshed on appearance and after a clear.
    @State private var tmdbCacheStats: TmdbCacheStatsV2?
    /// The YouTube & Vimeo section's state (M9e): the
    /// pasted URL, the in-flight flag, the result line,
    /// and the video whose player sheet is open.
    @State private var videoImportURL: String = ""
    @State private var isImportingVideo = false
    @State private var videoImportMessage: String?
    @State private var playingImportedVideo: ImportedVideoValueV2?

    // MARK: - Derived values (held state only)

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var livePlaylists: [PlaylistV2] {
        playlists.filter { $0.kind.isLive }
    }

    private var vodPlaylists: [PlaylistV2] {
        playlists.filter { $0.kind.isVod }
    }

    private var archiveCollections: [OnDemandSourceV2] {
        archiveSources.filter { $0.type == .archive_collection }
    }

    private var apiSources: [OnDemandSourceV2] {
        archiveSources.filter { $0.type == .archive_api }
    }

    private var otherArchiveSources: [OnDemandSourceV2] {
        archiveSources.filter { $0.type != .archive_collection && $0.type != .archive_api }
    }

    private var vodTitleCounts: [String: Int] {
        catalogCounts?.titleCounts ?? [:]
    }

    private var decadesPresent: [String] {
        catalogCounts?.decadesPresent ?? []
    }

    private var countsSignature: String {
        SettingsViewLogicV2.countsSignature(
            playlists: playlists.map { ($0.slug, $0.lastFetchedAt) },
            sources: archiveSources.map { ($0.id, $0.lastFetchedAt) })
    }

    private func playlistEnabled(_ playlist: PlaylistV2) -> Bool {
        ProfileStoreV2.isPlaylistEnabled(playlist, profile: activeProfile)
    }

    private func sourceEnabled(_ source: OnDemandSourceV2) -> Bool {
        ProfileStoreV2.isSourceEnabled(source, profile: activeProfile)
    }

    private var enabledSourceCount: Int {
        SettingsViewLogicV2.enabledCount(
            vodPlaylistStates: vodPlaylists.map(playlistEnabled),
            archiveStates: archiveSources.map(sourceEnabled))
    }

    private var allSourcesOn: Bool {
        SettingsViewLogicV2.allSourcesOn(
            vodPlaylistStates: vodPlaylists.map(playlistEnabled),
            archiveStates: archiveSources.map(sourceEnabled))
    }

    private var missingKnownSources: [KnownOnDemandSources.Entry] {
        SettingsViewLogicV2.missingKnownEntries(
            existingIds: Set(archiveSources.map(\.id)))
    }

    private var unloadedEnabledVodPlaylists: [PlaylistV2] {
        let ids = Set(SettingsViewLogicV2.unloadedEnabledIds(
            entries: vodPlaylists.map { ($0.slug, playlistEnabled($0)) },
            counts: catalogCounts?.titleCounts))
        return vodPlaylists.filter { ids.contains($0.slug) }
    }

    private var unloadedEnabledSources: [OnDemandSourceV2] {
        let ids = Set(SettingsViewLogicV2.unloadedEnabledIds(
            entries: archiveSources.map { ($0.id, sourceEnabled($0)) },
            counts: catalogCounts?.titleCounts))
        return archiveSources.filter { ids.contains($0.id) }
    }

    // MARK: - Bindings

    private func playlistEnabledBinding(for playlist: PlaylistV2) -> Binding<Bool> {
        Binding(
            get: { ProfileStoreV2.isPlaylistEnabled(playlist, profile: self.activeProfile) },
            set: { newValue in
                if let profile = self.activeProfile {
                    ProfileStoreV2.setPlaylistEnabled(newValue, for: playlist, profile: profile, context: self.modelContext)
                } else {
                    playlist.isEnabled = newValue
                    try? self.modelContext.save()
                }
            }
        )
    }

    private func sourceEnabledBinding(for source: OnDemandSourceV2) -> Binding<Bool> {
        Binding(
            get: { ProfileStoreV2.isSourceEnabled(source, profile: self.activeProfile) },
            set: { newValue in
                if let profile = self.activeProfile {
                    ProfileStoreV2.setSourceEnabled(newValue, id: source.id, profile: profile, context: self.modelContext)
                } else {
                    source.isEnabled = newValue
                    try? self.modelContext.save()
                }
            }
        )
    }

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

    // MARK: - Subtitles

    private func loadSnapshot(for playlist: PlaylistV2) -> SourceLoadSnapshotV2 {
        SourceLoadStateV2.snapshot(
            facts: SourceLoadFactsV2(playlist),
            progress: center.progress(for: playlist.slug),
            interrupted: center.interrupted(for: playlist.slug))
    }

    private func vpnFragment(for playlist: PlaylistV2) -> String? {
        SettingsViewLogicV2.vpnFragment(
            vpnOnly: playlist.vpnOnly,
            vpnDetected: vpnMonitor.isVpnDetected,
            privateRelayOnly: vpnMonitor.isPrivateRelayOnly)
    }

    private func vodSubtitle(for playlist: PlaylistV2) -> String {
        let snapshot = loadSnapshot(for: playlist)
        return SettingsViewLogicV2.vodSubtitle(
            count: catalogCounts?.titleCounts[playlist.slug],
            lastFetchedAt: playlist.lastFetchedAt,
            lastFetchError: playlist.lastFetchError,
            loadingLabel: snapshot.isLoading
                ? SourceLoadPresentationV2.label(for: snapshot, isVod: true) : nil,
            stateSuffix: SettingsViewLogicV2.playlistStateSuffix(
                authKindLabel: playlist.authKind == .none ? nil : playlist.authKind.label,
                vpnFragment: vpnFragment(for: playlist),
                isEnabled: playlistEnabled(playlist)))
    }

    private func archiveSubtitle(for source: OnDemandSourceV2) -> String {
        SettingsViewLogicV2.archiveSubtitle(
            kindLabel: source.kindLabel,
            count: catalogCounts?.titleCounts[source.id],
            lastFetchedAt: source.lastFetchedAt,
            lastFetchError: source.lastFetchError)
    }

    /// A stamp the catalog disagrees with does not get
    /// to suppress the retry (Eric, Dec 10: Riverman
    /// "Loaded, but nothing shows up"): once BOTH counts
    /// are in and a stamped playlist holds nothing for
    /// the kinds it feeds, the stamp is cleared with the
    /// reason on the row, so every missing-load offer
    /// sees it again. Never while a load is in flight,
    /// never on a guess (nil counts condemn nothing).
    private func healLoadedButEmpty() {
        var changed = false
        for playlist in playlists
        where center.progress(for: playlist.slug) == nil
            && SettingsViewLogicV2.isLoadedButEmpty(
                kind: playlist.kind,
                lastFetchedAt: playlist.lastFetchedAt,
                channelCount: channelCountsBySlug?[playlist.slug],
                titleCount: catalogCounts.map { $0.titleCounts[playlist.slug] ?? 0 }) {
            playlist.lastFetchedAt = nil
            playlist.epgLastFetchedAt = nil
            playlist.lastFetchError =
                "It was marked loaded but nothing was stored for it — load it again."
            changed = true
        }
        if changed { try? modelContext.save() }
    }

    private func liveSubtitle(for playlist: PlaylistV2) -> String {
        let base = SettingsViewLogicV2.liveSubtitle(
            kindLabel: playlist.kind.label,
            authKindLabel: playlist.authKind == .none ? nil : playlist.authKind.label,
            loadLabel: SourceLoadPresentationV2.label(for: loadSnapshot(for: playlist), isVod: false),
            vpnFragment: vpnFragment(for: playlist),
            isEnabled: playlistEnabled(playlist))
        // Committed reality on the row itself: "Loaded"
        // alone is bookkeeping; the counts are the store.
        var facts: [String] = []
        if let channels = channelCountsBySlug?[playlist.slug] {
            facts.append("\(channels.formatted()) channels stored")
        }
        if playlist.kind.isVod, let catalogCounts {
            facts.append("\((catalogCounts.titleCounts[playlist.slug] ?? 0).formatted()) titles")
        }
        return facts.isEmpty ? base : base + " · " + facts.joined(separator: " · ")
    }

    @ViewBuilder
    private func playlistRemoveSwipe(_ playlist: PlaylistV2) -> some View {
        Button(role: .destructive) {
            pendingRemovalSlug = playlist.slug
        } label: {
            Label("Remove", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func playlistRefreshSwipe(_ playlist: PlaylistV2) -> some View {
        Button {
            runner.refreshAll(targets: [playlist])
        } label: {
            Label(playlist.lastFetchedAt == nil ? "Load" : "Refresh",
                  systemImage: "arrow.clockwise")
        }
        .tint(.blue)
    }

    // MARK: - Rows

    private func vodPlaylistRow(_ playlist: PlaylistV2) -> some View {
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
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            playlistRemoveSwipe(playlist)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            playlistRefreshSwipe(playlist)
        }
    }

    private func archiveSourceRow(_ source: OnDemandSourceV2) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                Text(archiveSubtitle(for: source))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                detailSourceId = source.id
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.borderless)
            Toggle("", isOn: sourceEnabledBinding(for: source))
                .labelsHidden()
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingRemovalSourceId = source.id
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            List {
                areaRow(.sources, subtitle: sourcesStatus) { sourcesScreen }
                areaRow(.profile, subtitle: SettingsStatusLogicV2.profileSubtitle(
                    activeName: activeProfile?.name,
                    profileCount: profiles.count)) { profileScreen }
                areaRow(.playback, subtitle: SettingsStatusLogicV2.playbackSubtitle(
                    proxyEntries: proxyEntryCount)) { playbackScreen }
                areaRow(.data, subtitle: SettingsStatusLogicV2.dataSubtitle(
                    iCloudAvailable: icloudSync.isICloudAvailable,
                    tmdbKeySaved: tmdbSavedLastFour != nil)) { dataScreen }
                areaRow(.about, subtitle: RebuildInfo.versionLabel) { aboutScreen }
            }
            .navigationTitle("Settings")
            .task(id: countsSignature) {
                channelCountsBySlug = await services.admin
                    .channelCounts(slugs: playlists.map(\.slug)).countsBySlug
                catalogCounts = await services.catalog.counts()
                healLoadedButEmpty()
            }
            .task {
                // Once: the codes change only when playlists
                // do. One scan's byproducts, held in @State.
                if guideCountryCodes.isEmpty {
                    let scan = await services.guideCatalog.scan(
                        GuideFilterV2(slugs: playlists.map(\.slug)))
                    guideCountryCodes = scan.countryCounts.keys
                        .filter { !$0.isEmpty }
                        .sorted()
                }
            }
            .task {
                await loadWatchProviders()
            }
            .task {
                tmdbCacheStats = await services.tmdb.cacheStats()
            }
            .task {
                // Root-status values, once per appearance
                // of this task: one file-size read and the
                // log's held count. Neither is body work.
                if let url = modelContext.container.configurations.first?.url {
                    storageBytes = SettingsStorageV2.storeBytes(at: url)
                }
                proxyEntryCount = ProxyLog.shared.snapshot().count
            }
            .fullScreenCover(item: $playingImportedVideo) { video in
                ImportedVideoPlayerViewV2(
                    video: video, service: services.playbackService)
            }
            .sheet(isPresented: $showingAddPlaylist) {
                AddPlaylistViewV2(initialKind: addPlaylistKind)
            }
            .sheet(isPresented: Binding(
                get: { detailPlaylistSlug != nil },
                set: { if !$0 { detailPlaylistSlug = nil } }
            )) {
                if let slug = detailPlaylistSlug,
                   let playlist = playlists.first(where: { $0.slug == slug }) {
                    PlaylistDetailViewV2(
                        playlist: playlist, profile: activeProfile,
                        runner: services.runner, admin: services.admin,
                        titleCount: catalogCounts?.titleCounts[playlist.slug]
                    ) {
                        detailPlaylistSlug = nil
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { detailSourceId != nil },
                set: { if !$0 { detailSourceId = nil } }
            )) {
                if let id = detailSourceId,
                   let source = archiveSources.first(where: { $0.id == id }) {
                    OnDemandSourceDetailViewV2(
                        source: source, profile: activeProfile,
                        center: services.center, admin: services.admin,
                        titleCount: catalogCounts?.titleCounts[source.id]
                    ) {
                        detailSourceId = nil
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


    // MARK: - The five screens (M11d)

    /// The Sources root status, over the user-scale rows
    /// already held: a `both` playlist is ONE source,
    /// and only switched-on sources can need attention.
    private var sourcesStatus: String {
        let onPlaylists = playlists.filter(playlistEnabled)
        let onArchive = archiveSources.filter(sourceEnabled)
        return SettingsStatusLogicV2.sourcesSubtitle(
            total: playlists.count + archiveSources.count,
            on: onPlaylists.count + onArchive.count,
            failed: onPlaylists.filter { $0.lastFetchError != nil }.count
                + onArchive.filter { $0.lastFetchError != nil }.count,
            notLoaded: onPlaylists.filter { $0.lastFetchedAt == nil }.count
                + onArchive.filter { $0.lastFetchedAt == nil }.count)
    }

    // TYPE-ERASURE NOTE (Dec 20, 2026, the Settings
    // crash): every inline navigation destination in
    // this file enters through areaRow or subRow, and
    // both wrap it in AnyView on purpose. Without the
    // erasure, the opaque `some View` type of this
    // view's body expands the ENTIRE Settings tree
    // inline - five area screens, every sub-screen and
    // section, the Profile section's alerts and sheets -
    // into one recursive type name thousands of levels
    // deep. Merely asking the Swift runtime for that
    // type's metadata (which SwiftUI does when the
    // Profile section is built) recursed in demangling
    // until the stack hit its guard page:
    // EXC_BAD_ACCESS (code=2) at Section("Profile"),
    // frames 0-27 inside swift::Demangle, frame 35's
    // type string naming this whole tree. There is no
    // cycle - the graph is a finite tree - it simply
    // grew past the stack budget as screens were added
    // (the Dec 19 stack was the last straw). Erasing at
    // these two funnels keeps each screen's type its
    // own small root; rows, navigation and sheets are
    // unchanged, and the destination closure stays
    // lazy exactly as NavigationLink received it.
    private func areaRow<Destination: View>(
        _ area: SettingsAreaV2, subtitle: String,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            AnyView(destination())
        } label: {
            HStack(spacing: 14) {
                Image(systemName: area.systemImage)
                    .font(.title3)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(area.title)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// A sub-screen row: name, what is in it, chevron.
    /// The destination is type-erased for the same
    /// reason as in areaRow - see the note there.
    private func subRow<Destination: View>(
        _ title: String, subtitle: String? = nil,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            AnyView(destination())
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Sources: the list of sources itself (a long list
    /// of SOURCES is fine — it is not a list of options),
    /// status on every row, detail one tap in, and the
    /// things that add sources at the top and bottom
    /// where they belong.
    /// In a kid's own session (Settings already unlocked
    /// by a parent), Sources is where that kid's content
    /// is managed (Eric, Dec 13, 2026: "if you are in a
    /// kids profile, it should just be the sources tab?").
    /// One management view, two doors: here, and
    /// Settings → Profiles → the kid's row.
    @ViewBuilder
    private var kidContentSection: some View {
        if let activeProfile, activeProfile.settings.kind == .kids {
            Section("Sources & content for \(activeProfile.name)") {
                NavigationLink {
                    KidsApprovedContentViewV2(profile: activeProfile)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Content for \(activeProfile.name)")
                        Text(KidsApprovalLogicV2.countsLine(
                                titles: activeProfile.settings.approvedFilmKeys.count,
                                channels: activeProfile.settings.approvedChannelKeys.count)
                            + " — add or remove channels and titles, by title, category or rating")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("The switches below are \(activeProfile.name)'s: a source off here is off for \(activeProfile.name) only. Approving content switches its source on for \(activeProfile.name).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var sourcesScreen: some View {
        List {
            kidContentSection
            missingTitlesSection
            livePlaylistsSection
            onDemandSourcesSections
            Section("More sources") {
                subRow("Sample sources",
                       subtitle: "Free playlists and the Internet Archive, one at a time") {
                    List { sampleSourcesSection }
                        .navigationTitle("Sample sources")
                }
                if !missingKnownSources.isEmpty {
                    subRow("Not imported yet",
                           subtitle: "\(missingKnownSources.count) On Demand sources from the web app") {
                        List { notImportedSection }
                            .navigationTitle("Not imported yet")
                    }
                }
                subRow("YouTube & Vimeo",
                       subtitle: importedVideos.isEmpty
                           ? "No videos imported yet"
                           : "\(importedVideos.count) imported video\(importedVideos.count == 1 ? "" : "s")") {
                    List { importedVideosSection; ImportedGroupsSectionV2() }
                        .navigationTitle("YouTube & Vimeo")
                }
                subRow("Import config",
                       subtitle: "Playlists and sources from a playlists.json file or address") {
                    importConfigScreen
                }
            }
            if let sourceRemovalMessage {
                Section {
                    Text(sourceRemovalMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Sources")
        .confirmationDialog(
            "Remove “\(playlists.first { $0.slug == pendingRemovalSlug }?.name ?? "")”?",
            isPresented: Binding(
                get: { pendingRemovalSlug != nil },
                set: { if !$0 { pendingRemovalSlug = nil } })
        ) {
            Button("Remove playlist", role: .destructive) {
                if let playlist = playlists.first(where: { $0.slug == pendingRemovalSlug }) {
                    sourceRemovalMessage =
                        "Removing \(playlist.name) — its catalog clears in the background."
                    deletePlaylists([playlist])
                }
                pendingRemovalSlug = nil
            }
            Button("Cancel", role: .cancel) { pendingRemovalSlug = nil }
        } message: {
            Text("Its channels, titles, guide data and saved sign-in go with it. Favorites and resume positions stay, but will point at a source that is gone.")
        }
        .confirmationDialog(
            "Remove “\(archiveSources.first { $0.id == pendingRemovalSourceId }?.name ?? "")”?",
            isPresented: Binding(
                get: { pendingRemovalSourceId != nil },
                set: { if !$0 { pendingRemovalSourceId = nil } })
        ) {
            Button("Remove source", role: .destructive) {
                if let source = archiveSources.first(where: { $0.id == pendingRemovalSourceId }) {
                    sourceRemovalMessage =
                        "Removing \(source.name) — its titles clear in the background."
                    deleteArchiveSources([source])
                }
                pendingRemovalSourceId = nil
            }
            Button("Cancel", role: .cancel) { pendingRemovalSourceId = nil }
        } message: {
            Text("Its titles go with it, unless another source has the same title. It can be added again from Not imported yet or a config import.")
        }
    }

    /// Profile: who's watching first, then what that
    /// profile shows — one sub-screen per family, so no
    /// screen is dozens of unrelated switches.
    private var profileScreen: some View {
        List {
            profileSection
            Section("What shows") {
                subRow("Guide", subtitle: guideStatus) {
                    List { guideSection }
                        .navigationTitle("Guide")
                }
                subRow("On Demand", subtitle: "Title filters and the main rails") {
                    List { onDemandTogglesSection }
                        .navigationTitle("On Demand")
                }
                subRow("Genre rails", subtitle: showGenreRails ? "On" : "Off") {
                    List { genreRailsSection }
                        .navigationTitle("Genre rails")
                }
                subRow("Decade rails", subtitle: showDecadeRails ? "On" : "Off") {
                    List { decadeRailsSection }
                        .navigationTitle("Decade rails")
                }
                subRow("TMDB lists", subtitle: "Popular, Top rated, and the rest") {
                    List { curatedRailsSection }
                        .navigationTitle("TMDB lists")
                }
                subRow("Film details", subtitle: "TMDB details and Where to watch") {
                    List { filmDetailsSection }
                        .navigationTitle("Film details")
                }
                subRow("Watch providers", subtitle: providersStatus) {
                    watchProvidersScreen
                }
            }
            if activeProfileKind != ProfileKindV2.kids.rawValue {
            Section("History") {
                subRow("Recently Watched",
                       subtitle: recentlyWatched.isEmpty && resumeRows.isEmpty
                           ? "Nothing watched yet"
                           : "\(recentlyWatched.count) channel\(recentlyWatched.count == 1 ? "" : "s"), \(resumeRows.count) in Continue Watching") {
                    List {
                        continueWatchingSection
                        recentlyWatchedSection
                    }
                        .navigationTitle("Recently Watched")
                }
            }
            }
        }
        .navigationTitle("Profile")
    }

    private var guideStatus: String {
        var parts: [String] = []
        if favoritesOnly { parts.append("Favorites only") }
        if onlyGuideData { parts.append("Only guide data") }
        if !defaultGuideCountry.isEmpty {
            parts.append(defaultGuideCountry == "xx"
                ? "Unknown country" : defaultGuideCountry.uppercased())
        }
        return parts.isEmpty ? "Everything shows" : parts.joined(separator: " · ")
    }

    private var providersStatus: String {
        if tmdbSavedLastFour == nil { return "Needs a TMDB key" }
        let off = providerPrefs.values.filter { !$0.isEnabled }.count
        return off == 0 ? "All providers show" : "\(off) hidden"
    }

    /// Playback: there are no engine preferences — the
    /// player is chosen per stream — so the screen says
    /// that, then the two diagnostics that exist.
    private var playbackScreen: some View {
        List {
            Section("Player") {
                Text("The player is chosen automatically for each stream: the native player where it can play the format, VLC where it cannot, through the local proxy on this device either way. Buffering and VLC decoding below are the choices — a stream that fails says what the host answered, and the proxy log below has the requests.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            QualitySettingsSectionV2()
            BufferSettingsSectionV2()
            DecodingSettingsSectionV2()
            WeakStreamSettingsSectionV2()
            Section("Diagnostics") {
                subRow("VPN", subtitle: vpnStatusText) {
                    List { vpnSection }
                        .navigationTitle("VPN")
                }
                subRow("Proxy log",
                       subtitle: proxyEntryCount == 0
                           ? "No requests yet this session"
                           : "The last \(proxyEntryCount) requests the local proxy made") {
                    ProxyLogViewV2()
                }
            }
        }
        .navigationTitle("Playback")
    }

    /// Data: config in and out, sync, TMDB, storage.
    /// Destructive tools stay at the bottom of their own
    /// sub-screen (the TMDB cache clear); no reset exists
    /// in the app and none is invented.
    private var dataScreen: some View {
        List {
            Section("Diagnostics") {
                subRow("From Apple TV",
                       subtitle: "The last playback attempt, through iCloud, ready to copy") {
                    LastDiagnosticsViewV2()
                }
            }
            Section("Config") {
                subRow("Import config",
                       subtitle: "From a playlists.json file, or an address") {
                    importConfigScreen
                }
                Button("Export config…") { exportConfig() }
                if let exportMessage {
                    Text(exportMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                subRow("iCloud sync",
                       subtitle: icloudSync.isICloudAvailable
                           ? "Available" : "Not available") {
                    List { syncSection }
                        .navigationTitle("iCloud sync")
                }
                subRow("TMDB",
                       subtitle: tmdbSavedLastFour == nil
                           ? "No API key saved" : "API key saved") {
                    List {
                        tmdbKeySection
                        tmdbCacheSection
                    }
                    .navigationTitle("TMDB")
                }
            }
            SeriesGroupingSettingsSectionV2(container: modelContext.container)
            Section("Storage") {
                LabeledContent("Library on this device",
                               value: SettingsStatusLogicV2.storageText(bytes: storageBytes))
                Text("Channels, films, guide data, favorites and resume positions, in this device's own store. Playlists are re-fetched from their hosts; nothing here is uploaded anywhere.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Data")
    }

    /// Import config, both ways in: the file picker the
    /// iPhone always had, and the address fetch the TV
    /// needed (ConfigURLImportV2 — same format, same
    /// secret rules, useful here too when the file is on
    /// a computer on the same network).
    private var importConfigScreen: some View {
        List {
            Section {
                Button("Import config file (playlists.json)…") { showingImporter = true }
                if let importMessage {
                    Text(importMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Copy config/playlists.json from the IPTV web app repo (CoderCookE/iptv) to this phone, then import it here — it holds the web app's playlists plus the On Demand sources. Nothing is bundled in the app itself.")
            }
            Section {
                TextField("https://…/playlists.json", text: $configURLText)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button(isImportingConfigURL ? "Importing…" : "Import from this address") {
                    Task { await importConfigFromURL() }
                }
                .disabled(configURLText.trimmingCharacters(in: .whitespaces).isEmpty
                          || isImportingConfigURL)
                if let configURLMessage {
                    Text(configURLMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("From an address")
            } footer: {
                Text("Serve playlists.json somewhere this device can reach — a computer on the same network is enough — and type its address. This is how the Apple TV imports, since it has no Files app. A config can carry sign-ins: they move to the Keychain on import and are never stored with a playlist, but the file itself is plain text, and a plain http address can be read by anyone on the network — serve it briefly, or use https, and delete the file afterwards.")
            }
        }
        .navigationTitle("Import config")
    }

    private var aboutScreen: some View {
        List {
            Section {
                LabeledContent("Version", value: RebuildInfo.versionLabel)
            }
            Section("What changed") {
                EmptyView()
            }
            WhatsNewSectionsV2()
            Section {
                Text("A private TV guide and player. It ships with no channels or films — you add your own playlists. Your playlists, favorites, and watch history stay on this device.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Sources, profiles, settings, favorites and resume positions sync between iPhone and Apple TV through iCloud; passwords, the TMDB key, and the downloaded library never do — each device builds its own from the synced definitions.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("About")
    }

    /// Fetch a config from the typed address and import
    /// it through the one import path. The address is
    /// not stored or logged (ConfigURLImportV2).
    private func importConfigFromURL() async {
        guard !isImportingConfigURL else { return }
        isImportingConfigURL = true
        defer { isImportingConfigURL = false }
        do {
            let url = try ConfigURLImportV2.validatedURL(configURLText)
            let data = try await ConfigURLImportV2.fetchData(from: url)
            let config = try ConfigURLImportV2.decode(data)
            let summary = ConfigImportV2.importConfig(
                config,
                existingPlaylists: playlists,
                existingSources: archiveSources,
                context: modelContext)
            configURLMessage = summary.message
                + " New sources are in Settings → Sources; load them there or open the Guide."
            ICloudSettingsSync.shared.pushSoon()
        } catch {
            configURLMessage = error.localizedDescription
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var onDemandSourcesSections: some View {
        if vodPlaylists.isEmpty && archiveSources.isEmpty {
            Section {
                Text("No On Demand sources yet. Add one by URL, load a sample, or import a config in Data.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Add VOD playlist") {
                    addPlaylistKind = .vod
                    showingAddPlaylist = true
                }
                loadSamplesRows
            } header: {
                Text("On Demand sources")
            } footer: {
                Text("One toggle per source. Turning a source off removes its titles from the grid, rails, search, Continue Watching, and counts; turning it back on restores them without re-downloading. A playlist marked Live + On Demand appears in both lists and has one switch — turning it off here hides it from the Guide and On Demand too. To bring sources in from a config file, use Import config below or in Data.")
            }
        } else {
            Section {
                HStack {
                    Text("\(enabledSourceCount) of \(vodPlaylists.count + archiveSources.count) on")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(allSourcesOn ? "All off" : "All on") {
                        setAllSources(!allSourcesOn)
                    }
                    .font(.subheadline)
                }
            } header: {
                Text("On Demand sources")
            } footer: {
                Text("One toggle per source. Turning a source off removes its titles from the grid, rails, search, Continue Watching, and counts; turning it back on restores them without re-downloading. A playlist marked Live + On Demand appears in both lists and has one switch — turning it off here hides it from the Guide and On Demand too. To bring sources in from a config file, use Import config below or in Data.")
            }
            if !vodPlaylists.isEmpty {
                Section {
                    ForEach(vodPlaylists) { playlist in
                        vodPlaylistRow(playlist)
                    }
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
                } header: {
                    Text("Archive collections")
                }
            }
            if !apiSources.isEmpty {
                Section {
                    ForEach(apiSources) { source in
                        archiveSourceRow(source)
                    }
                } header: {
                    Text("API sources")
                }
            }
            if !otherArchiveSources.isEmpty {
                Section {
                    ForEach(otherArchiveSources) { source in
                        archiveSourceRow(source)
                    }
                } header: {
                    Text("Other sources")
                }
            }
        }
    }

    /// The Load sample sources rows, shared by the two
    /// empty add-source areas (the On Demand sources
    /// empty section and the Live TV section's empty
    /// state): the per-sample core inserts whichever
    /// samples are missing — on any install, however it
    /// was set up, where the launch seed's both-empty
    /// guard may never fire again — and the result's
    /// one line answers here. The inserted rows arrive
    /// through this view's own @Querys, so the sections
    /// re-render with them as ordinary sources, and
    /// Load missing titles above fetches their titles.
    @ViewBuilder
    private var loadSamplesRows: some View {
        Button("Load sample sources") {
            Task { await loadSampleSources() }
        }
        .disabled(isSeedingSamples)
        if let sampleSeedMessage {
            Text(sampleSeedMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// The sample LIST (Dec 10, 2026): one row per
    /// sample, always here — not only in the empty states,
    /// so a sample added later (Pluto) is reachable on an
    /// install that already has sources. Each row loads
    /// only its own sample and answers with its own
    /// outcome; a loaded sample says so instead of
    /// offering a button that would do nothing. Inserted
    /// rows are ordinary sources above; their channels /
    /// titles load through the existing offers.
    /// The whole catalogue (M11d): every web-app source,
    /// grouped, each row its own opt-in load; a loaded
    /// row opens the source detail, where Remove is.
    @ViewBuilder
    private var sampleSourcesSection: some View {
        ForEach(SampleGroupV2.allCases, id: \.self) { group in
            Section {
                ForEach(SampleCatalogueV2.entries(in: group)) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.label)
                            Text(entry.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if entry.isPresent(
                            playlistSlugs: Set(playlists.map(\.slug)),
                            playlistURLs: Set(playlists.map(\.url)),
                            sourceIds: Set(archiveSources.map(\.id))) {
                            Button("Loaded") {
                                if entry.isPlaylist {
                                    detailPlaylistSlug = playlists.first {
                                        $0.slug == entry.slug || $0.url == entry.url
                                    }?.slug
                                } else {
                                    detailSourceId = archiveSources.first {
                                        $0.id == entry.knownSourceId
                                            || (entry.knownSourceId == "ia-feature"
                                                && $0.id == SampleSeedV2.archiveSourceId)
                                    }?.id
                                }
                            }
                            .buttonStyle(.borderless)
                        } else {
                            Button("Load") {
                                Task { await loadCatalogue(entry) }
                            }
                            .buttonStyle(.borderless)
                            .disabled(isSeedingSamples)
                        }
                    }
                }
            } header: {
                Text(group.title)
            } footer: {
                if group == .adult {
                    Text("Adult sources, opt-in only. The Guide's adult filter still governs whether their channels show. Counts are from when each list was checked; a list being up does not promise every channel plays.")
                }
            }
        }
        if let sampleSeedMessage {
            Section {
                Text(sampleSeedMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func loadCatalogue(_ entry: SampleCatalogueEntryV2) async {
        isSeedingSamples = true
        let outcome = await SampleSeedService(
            container: modelContext.container).loadCatalogue(entry)
        sampleSeedMessage = outcome == .failed
            ? "\(entry.label) couldn't be added. Try again."
            : "\(entry.label) added. Its channels or titles load from Sources."
        ICloudSettingsSync.shared.pushSoon()
        isSeedingSamples = false
    }

    private func samplePresent(_ sample: SampleSourceV2) -> Bool {
        if let slug = sample.playlistSlug {
            return playlists.contains { $0.slug == slug }
        }
        return archiveSources.contains { $0.id == SampleSeedV2.archiveSourceId }
    }

    private func loadSample(_ sample: SampleSourceV2) async {
        isSeedingSamples = true
        let outcome = await SampleSeedService(
            container: modelContext.container).loadSample(sample)
        sampleSeedMessage = sample.message(for: outcome)
        isSeedingSamples = false
    }

    private func loadSampleSources() async {
        isSeedingSamples = true
        let result = await SampleSeedService(
            container: modelContext.container).loadSamples()
        sampleSeedMessage = result.message
        isSeedingSamples = false
    }

    /// The load-what-is-missing action, at the TOP of
    /// Sources when it applies (M11d): it is the everyday
    /// reason to open the screen after an import. The
    /// never-imported catalogue is its own sub-screen
    /// below — ten Add rows are not an everyday scroll.
    @ViewBuilder
    private var missingTitlesSection: some View {
        if !unloadedEnabledSources.isEmpty || !unloadedEnabledVodPlaylists.isEmpty {
            Section {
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
            } header: {
                Text("Missing titles")
            } footer: {
                Text("Fetches the titles of every switched-on On Demand source that has none yet. A source that still shows 0 titles after loading says why in its row.")
            }
        }
    }

    private var notImportedSection: some View {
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
                        modelContext.insert(SettingsViewLogicV2.makeSourceV2(from: entry))
                        try? modelContext.save()
                    }
                }
            }
        } footer: {
            Text("These are the web app's On Demand sources that this phone has never imported. Adding one switches it on; Load missing titles in Sources fetches its titles.")
        }
    }

    private var livePlaylistsSection: some View {
        Section {
            if livePlaylists.isEmpty {
                Text("No live playlists yet. This app ships with none — add your own below.")
                    .foregroundStyle(.secondary)
                loadSamplesRows
            }
            ForEach(livePlaylists) { playlist in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                        Text(liveSubtitle(for: playlist))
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
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    playlistRemoveSwipe(playlist)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    playlistRefreshSwipe(playlist)
                }
            }
            Button("Add Playlist") {
                addPlaylistKind = .live
                showingAddPlaylist = true
            }
        } header: {
            Text("Live TV playlists")
        } footer: {
            Text("A playlist marked Live + On Demand also appears under On Demand sources, with one shared switch — turning it off here hides it from On Demand too. Tap the info button on a row to manage it — on/off, sign-in, VPN-only, or delete. Sign-in shows only that credentials are saved, never the secret itself.")
        }
    }

    private var profileSection: some View {
        Section("Profile") {
            Picker("Profile", selection: Binding(
                get: { activeProfile?.id ?? "" },
                set: { id in
                    if let target = profiles.first(where: { $0.id == id }) {
                        // Locks are never bypassed from Settings.
                        if ProfilePinV2.requirement(
                            fromKind: activeProfile?.settings.kind ?? .standard,
                            toKind: target.settings.kind,
                            targetLocked: target.settings.isPinLocked
                                && target.id != activeProfile?.id,
                            parentPinSet: ParentPinV2.isSet,
                                requirePinToSwitch: activeProfile?.settings.requirePinToSwitchProfiles ?? false) != .none {
                            NotificationCenter.default.post(
                                name: .iptvSwitchProfileRequested, object: nil)
                        } else {
                            ProfileStoreV2.switchProfile(to: target, profiles: profiles, context: modelContext)
                        }
                    }
                }
            )) {
                ForEach(profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            .disabled(activeProfileKind == ProfileKindV2.kids.rawValue)
            Text("Profiles share your playlists and library. Favorites, history, which sources are shown and which filters are on belong to the profile, and switching applies that profile's own.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let activeProfile {
                LabeledContent("Kind", value: activeProfile.settings.kind == .kids
                    ? "Kids — adult categories locked off" : "Standard")
            }
            Button {
                NotificationCenter.default.post(
                    name: .iptvSwitchProfileRequested, object: nil)
            } label: {
                Label("Switch profile (log out)", systemImage: "person.2.arrow.trianglehead.counterclockwise")
            }
            if activeProfileKind != ProfileKindV2.kids.rawValue {
                Button(ParentPinV2.isSet ? "Change parent PIN…" : "Set parent PIN…") {
                    pinSetupEntry = ""; parentPinCurrentEntry = ""
                    parentPinRecovered = false
                    showingPinSetup = true
                }
                if ParentPinV2.isSet {
                    Button("Forgot the parent PIN?") {
                        Task {
                            if await ParentPinRecoveryV2.authenticateDevice() {
                                pinSetupEntry = ""; parentPinCurrentEntry = ""
                                parentPinRecovered = true
                                showingPinSetup = true
                            } else {
                                profilePinMessage = "Device authentication did not pass, so the parent PIN was not reset."
                            }
                        }
                    }
                    Text("Changing it asks for the current PIN. Forgot it: Face ID or this phone's passcode resets it here, and the TV follows by sync.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let activeProfile, activeProfile.settings.kind == .standard {
                    // Approved lists live on the kids profiles;
                    // counts here, management from each title's
                    // card (the list screen is the next slice).
                    ForEach(profiles.filter { $0.settings.kind == .kids }) { kid in
                        if KidsParentV2.canManage(
                            active: activeProfile, kid: kid, in: profiles) {
                            NavigationLink {
                                KidsApprovedContentViewV2(profile: kid)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Content for \(kid.name) — approved, categories & ratings")
                                    Text(KidsParentV2.relationshipLine(kid: kid, in: profiles)
                                         + " · " + KidsApprovalLogicV2.countsLine(
                                            titles: kid.settings.approvedFilmKeys.count,
                                            channels: kid.settings.approvedChannelKeys.count))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Button {
                                overrideKid = kid
                            } label: {
                                Label("\(kid.name) — Approved content (parent-control PIN)",
                                      systemImage: "lock")
                            }
                            Text(KidsParentV2.relationshipLine(kid: kid, in: profiles)
                                 + ". The parent manages day to day; the parent-control PIN lets another adult step in.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !KidsParentV2.kids(of: activeProfile, in: profiles).isEmpty,
                       !activeProfile.settings.isPinLocked {
                        Text("Suggested: a PIN on your profile keeps kids from switching into it. Optional — the profile PIN below locks entry to this profile; the parent-control PIN is separate and guards kids settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                KidsEmptyApprovalViewV2()
                Text("This is a kids profile: only parent-approved titles and channels show, and profile settings are locked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let activeProfile {
                Button(activeProfile.settings.isPinLocked
                       ? "Change or remove profile PIN…" : "Set profile PIN…") {
                    currentPinEntry = ""; replacementPin = ""
                    showingProfilePin = true
                }
                Text(activeProfile.settings.isPinLocked
                     ? "This profile is locked with a 4-digit PIN on every device. The parent PIN can always unlock or reset it."
                     : "A 4-digit profile PIN locks this profile on every device. The parent PIN is separate and can always unlock it.")
                    .font(.caption).foregroundStyle(.secondary)
                if let profilePinMessage {
                    Text(profilePinMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Add profile…") { showingAddProfile = true }
                .disabled(activeProfileKind == ProfileKindV2.kids.rawValue)
            if profiles.count > 1 {
                Button("Rename this profile…") { renameName = activeProfile?.name ?? ""; showingRenameProfile = true }
                if let activeProfile,
                   let blocker = KidsParentV2.deletionBlocker(activeProfile, in: profiles) {
                    Text(blocker).font(.caption).foregroundStyle(.secondary)
                } else {
                    if ProfilePinV2.deleteOffered(
                        kind: activeProfile?.settings.kind ?? .standard,
                        parentPinSet: ParentPinV2.isSet) {
                        Button("Delete this profile", role: .destructive) {
                            deletePinEntry = ""; showingDeleteProfile = true
                        }
                    } else {
                        Text("Deleting a kids profile needs a parent PIN on this device. Set one from a standard profile first.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .alert("Parent PIN", isPresented: $showingPinSetup) {
            if ParentPinV2.isSet && !parentPinRecovered {
                SecureField("Current parent PIN", text: $parentPinCurrentEntry)
                    .keyboardType(.numberPad)
            }
            SecureField("New PIN, 4 or more digits", text: $pinSetupEntry)
                .keyboardType(.numberPad)
            Button("Save PIN") {
                if ParentPinRecoveryV2.changeAllowed(
                    pinSet: ParentPinV2.isSet && !parentPinRecovered,
                    currentMatches: ParentPinV2.verify(parentPinCurrentEntry),
                    newPinValid: ParentPinV2.isValidShape(pinSetupEntry)) {
                    ParentPinV2.set(pinSetupEntry)
                    profilePinMessage = "Parent PIN saved."
                } else {
                    profilePinMessage = "That current PIN did not match, or the new one is under 4 digits. Nothing changed."
                }
                pinSetupEntry = ""; parentPinCurrentEntry = ""
                parentPinRecovered = false
            }
            Button("Cancel", role: .cancel) { pinSetupEntry = "" }
        } message: {
            Text("Asked when leaving a kids profile. It syncs between your devices as a salted hash, never the PIN itself, so one parent PIN works everywhere.")
        }
        .alert("Profile PIN", isPresented: $showingProfilePin) {
            if activeProfile?.settings.isPinLocked == true {
                SecureField("Current or parent PIN", text: $currentPinEntry)
                    .keyboardType(.numberPad)
            }
            SecureField("New 4-digit PIN", text: $replacementPin)
                .keyboardType(.numberPad)
            Button("Save") { changeProfilePin(to: replacementPin) }
            if activeProfile?.settings.isPinLocked == true {
                Button("Remove PIN", role: .destructive) { changeProfilePin(to: "") }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Exactly 4 digits. It syncs as a salted hash, never the PIN itself.")
        }
        .sheet(isPresented: $showingAddProfile) {
            AddProfileViewV2(switchToStandard: true)
        }
        .sheet(item: $overrideKid) { kid in
            KidsParentApprovalGateV2(profile: kid, requiresPin: true)
        }
        .alert("Rename profile", isPresented: $showingRenameProfile) {
            TextField("Profile name", text: $renameName)
            Button("Rename") { renameProfile() }
            Button("Cancel", role: .cancel) { renameName = "" }
        }
        .alert("Delete this profile?", isPresented: $showingDeleteProfile) {
            if deleteRequirement != .none {
                SecureField(ProfilePinV2.deletePinPrompt(deleteRequirement),
                            text: $deletePinEntry)
                    .keyboardType(.numberPad)
            }
            Button("Delete", role: .destructive) { deleteActiveProfile() }
            Button("Cancel", role: .cancel) { deletePinEntry = "" }
        } message: {
            Text(deleteRequirement == .none
                 ? "The profile's saved settings, history and favorites go with it. Your playlists and library are shared and stay. You will go back to Who is watching."
                 : "Enter the PIN to delete this profile. Its saved settings, history and favorites go with it; playlists and the library are shared and stay. You will go back to Who is watching.")
        }
    }


    /// The Sync section — v1's, verbatim (SettingsView):
    /// the engine's state, what syncs and what never
    /// does, and Sync now. Added at M10 when the
    /// engine's payload moved to the v2 rows.
    private var syncSection: some View {
        Section("Sync") {
            HStack {
                Text("iCloud sync")
                Spacer()
                Text(icloudSync.status.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(ICloudSyncCopyV2.whatSyncs)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(ICloudSyncCopyV2.whatNever)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !icloudSync.isICloudAvailable {
                Text(ICloudSyncCopyV2.unavailable)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(ICloudSyncCopyV2.appleOnly)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                    Task { await icloudSync.syncNow() }
                } label: {
                    if icloudSync.isSyncing {
                        HStack { ProgressView(); Text("Syncing...") }
                    } else {
                        Text("Sync now")
                    }
                }
                .disabled(icloudSync.isSyncing)
                .font(.subheadline)
            Text(KvsStatusV2.usageLine(bytes: icloudSync.statusFacts.usageBytes))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let received = icloudSync.statusFacts.lastExternalChangeAt {
                Text("Settings last received from another device \(received.formatted(date: .abbreviated, time: .standard)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let last = icloudSync.lastSyncAt {
                Text("Last synced \(last.formatted(date: .abbreviated, time: .standard)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let note = icloudSync.lastSyncNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let push = icloudSync.lastPushAt {
                Text("Last sent to iCloud \(push.formatted(date: .abbreviated, time: .standard)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let pull = icloudSync.lastPullAt {
                Text("Last checked iCloud \(pull.formatted(date: .abbreviated, time: .standard)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let detail = icloudSync.syncDetail {
                Text(detail)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let gate = icloudSync.gateSyncNote {
                Text(gate)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var vpnSection: some View {
        Section("VPN") {
            HStack(spacing: 10) {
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
    }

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

    private var tmdbKeySection: some View {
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
                        providersLoaded = false
                        providerDirectory = []
                        providerPrefs = [:]
                        providerGroups = []
                        providersError = nil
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
    }

    private var onDemandTogglesSection: some View {
        Section("On Demand") {
            Toggle("Hide titles with no playable source", isOn: $hideUnplayable)
            Toggle("Hide WEBM-only titles", isOn: $hideWebmOnly)
            Toggle("Local only — only titles that play in this app", isOn: $localOnly)
            Toggle("Show Featured today", isOn: $showFeatured)
            Toggle("Show Continue Watching", isOn: $showContinueWatching)
            Toggle("Show YouTube & Vimeo rail", isOn: $showImportedVideos)
            Toggle("Show Trending rail", isOn: $showTrending)
            Toggle("Show For you (suggestions) rail", isOn: $showSuggestions)
            Toggle("Show Newly added to the library", isOn: $showNewlyAdded)
            Toggle("Show Highest rated in the library", isOn: $showHighestRated)
        }
    }

    private var genreRailsSection: some View {
        Section {
            Toggle("Show genre rails", isOn: $showGenreRails)
            ForEach(FilmGenresV2.canonical, id: \.self) { genre in
                Toggle("Show \(genre)", isOn: railShownBinding(raw: $hiddenGenreRailsRaw, id: genre))
                    .disabled(!showGenreRails)
            }
        } header: {
            Text("Genre rails")
        } footer: {
            Text("One toggle per genre rail. The master hides every genre rail; one genre off hides just that rail. A genre with no titles yet shows nothing either way — its toggle still works once titles with that genre arrive.")
        }
    }

    private var decadeRailsSection: some View {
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
    }

    /// The curated TMDB lists' toggles (M9d): one per
    /// list, over the same HiddenRailSet the On Demand
    /// tab filters with. The lists are fixed (the
    /// service's eight), so — unlike genres and
    /// decades — every toggle is always listed; a list
    /// whose titles are not cached yet simply shows no
    /// rail until the warm has them.
    private var curatedRailsSection: some View {
        Section {
            ForEach(TmdbCuratedListV2.allCases, id: \.rawValue) { list in
                Toggle(list.label, isOn: railShownBinding(raw: $hiddenCuratedRailsRaw, id: list.rawValue))
            }
        } header: {
            Text("TMDB lists")
        } footer: {
            Text("One toggle per curated TMDB list (Popular, Top rated, and the rest, for the Movies/TV mode you're in). A list off hides just that rail in On Demand.")
        }
    }

    private var filmDetailsSection: some View {
        Section("Film details") {
            Toggle("Show TMDB details (synopsis, cast, rating)", isOn: $showTmdbDetails)
            Toggle("Show Where to watch", isOn: $showWhereToWatch)
        }
    }

    // MARK: - Watch providers (M9)

    /// Watch providers, sectioned by type — one real
    /// section per type (Free, Ads, Subscription, Rent,
    /// Buy, Other) instead of one flat list with bold
    /// category rows. Each section keeps its own
    /// per-provider toggles and its own All on/off, and
    /// a provider with no type yet lands in Other.
    /// (v1's sections; the v2 mechanics differ — the
    /// rows are held VALUES from the TMDB directory plus
    /// the cache store's preferences, and a toggle
    /// writes back through the store, then clears the
    /// cached per-title provider rows so a switched-off
    /// provider's stale entries do not keep showing.)
    /// M11d: one sub-screen per category. The directory
    /// runs to dozens of providers; as sections of one
    /// list they were the longest scroll in Settings.
    /// The category row says how many are hidden, the
    /// category screen holds the switches and its own
    /// All on/off — same toggles, same writes.
    private var watchProvidersScreen: some View {
        List {
            if tmdbSavedLastFour == nil {
                Section {
                    Text("Add a TMDB API key in Settings → Data → TMDB to load the provider list. Providers you turn off never appear in film details.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if !providersLoaded {
                Section { ProgressView("Loading providers…") }
            } else if providerGroups.isEmpty {
                Section {
                    Text(providersError ?? "TMDB returned no providers.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(providerGroups) { group in
                        let hidden = group.rows.filter { !$0.isEnabled }.count
                        subRow(group.category.rawValue,
                               subtitle: hidden == 0
                                   ? "\(group.rows.count) providers, all showing"
                                   : "\(group.rows.count) providers · \(hidden) hidden") {
                            providerGroupScreen(categoryId: group.id)
                        }
                    }
                } footer: {
                    Text("Providers you turn off never appear in film details' Where to watch.")
                }
            }
        }
        .navigationTitle("Watch providers")
    }

    /// One category's switches, read from the held
    /// groups by id so a toggle's own update re-renders
    /// this screen instead of a captured copy.
    @ViewBuilder
    private func providerGroupScreen(categoryId: String) -> some View {
        if let group = providerGroups.first(where: { $0.id == categoryId }) {
            List {
                Section {
                    Button(group.allOn ? "All off" : "All on") {
                        setProviderGroup(group, on: !group.allOn)
                    }
                }
                Section {
                    ForEach(group.rows) { row in
                        Toggle(row.name, isOn: providerEnabledBinding(for: row))
                    }
                }
            }
            .navigationTitle(group.category.rawValue)
        } else {
            Text("These providers are no longer listed.")
                .foregroundStyle(.secondary)
        }
    }

    private func providerEnabledBinding(
        for row: SettingsViewLogicV2.ProviderToggleRowV2
    ) -> Binding<Bool> {
        Binding(
            get: { providerPrefs[row.providerId]?.isEnabled ?? row.isEnabled },
            set: { setProvider(row, on: $0) })
    }

    /// One toggle: held state first (the switch's
    /// answer), then the store write and the scoped
    /// invalidation behind it.
    private func setProvider(
        _ row: SettingsViewLogicV2.ProviderToggleRowV2, on: Bool
    ) {
        applyProviderState(row, on: on)
        let tmdb = services.tmdb
        Task {
            await tmdb.store.setProviderEnabled(
                providerId: row.providerId, name: row.name, isEnabled: on)
            _ = await tmdb.invalidateForProviderChange()
        }
    }

    /// A section's All on/off: every changed row's held
    /// state, then the writes and ONE invalidation.
    private func setProviderGroup(
        _ group: SettingsViewLogicV2.ProviderToggleGroupV2, on: Bool
    ) {
        let changed = group.rows.filter { $0.isEnabled != on }
        guard !changed.isEmpty else { return }
        for row in changed { applyProviderState(row, on: on) }
        let tmdb = services.tmdb
        Task {
            for row in changed {
                await tmdb.store.setProviderEnabled(
                    providerId: row.providerId, name: row.name, isEnabled: on)
            }
            _ = await tmdb.invalidateForProviderChange()
        }
    }

    /// Mutate the held preferences for one row and
    /// recompute the held groups from them.
    private func applyProviderState(
        _ row: SettingsViewLogicV2.ProviderToggleRowV2, on: Bool
    ) {
        let existing = providerPrefs[row.providerId]
        providerPrefs[row.providerId] = ProviderPrefStateV2(
            name: existing?.name ?? row.name,
            isEnabled: on,
            lastSeenCategory: existing?.lastSeenCategory ?? row.category.rawValue)
        refreshProviderGroups()
    }

    private func refreshProviderGroups() {
        providerGroups = SettingsViewLogicV2.watchProviderGroups(
            directory: providerDirectory, prefs: providerPrefs)
    }

    /// Load the TMDB provider directory (cached 7 days
    /// by the service) and the recorded preferences,
    /// once per key. A load that finds neither says so
    /// plainly instead of spinning forever.
    private func loadWatchProviders() async {
        guard tmdbSavedLastFour != nil, !providersLoaded else { return }
        providersLoaded = true
        providerDirectory = await services.tmdb.providerDirectory()
        providerPrefs = await services.tmdb.store.providerPrefs()
        refreshProviderGroups()
        if providerDirectory.isEmpty && providerPrefs.isEmpty {
            providersError = "Couldn't load providers from TMDB — check the key and try again later."
        }
    }

    // MARK: - TMDB cache + imported videos (M9e)

    /// The TMDB cache section (assigned to M9 by the
    /// M6 amendment): the held stats and a clear that
    /// goes through the service's own cache store —
    /// every kind, key and preferences untouched.
    private var tmdbCacheSection: some View {
        Section {
            if let stats = tmdbCacheStats {
                Text(stats.count == 0
                     ? "The TMDB cache is empty."
                     : "\(stats.count) cached TMDB \(stats.count == 1 ? "entry" : "entries").")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Button("Clear TMDB cache", role: .destructive) {
                Task {
                    _ = await services.tmdb.clearCache()
                    tmdbCacheStats = await services.tmdb.cacheStats()
                }
            }
            .disabled(tmdbCacheStats?.count == 0)
        } header: {
            Text("TMDB cache")
        } footer: {
            Text("Deletes the saved TMDB details, Where to watch, recommendations, trending, search results, and provider list. The next time a film is opened the app fetches them again. The TMDB API key, favorites, playlists, and resume positions are not touched.")
        }
    }

    /// The YouTube & Vimeo section (M9e): v1's import
    /// manager on the v2 service — the paste field, the
    /// grouped list (the grouping is SettingsViewLogicV2's
    /// pure function over the @Query rows converted to
    /// values; the imported table is user-scale), play
    /// opening the imported player sheet, removals
    /// through the import service's own context.
    private var importedVideosSection: some View {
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
                ForEach(importedVideoGroups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(group.group)
                                .font(.subheadline)
                                .bold()
                            Spacer()
                            if let playlistKey = group.playlistKey {
                                Button("Remove playlist") {
                                    removeImportedPlaylist(key: playlistKey)
                                }
                                .font(.subheadline)
                                .foregroundStyle(.red)
                            }
                        }
                        ForEach(group.videos) { video in
                            importedVideoRow(video)
                        }
                    }
                }
            }
        } header: {
            Text("YouTube & Vimeo")
        } footer: {
            Text("Paste a YouTube or Vimeo link — a single video, a playlist, or a channel — and it joins On Demand in the YouTube & Vimeo rail. It plays in the native player, through the local proxy on this device. No sign-in. If YouTube won't give the native player a stream, a YouTube video falls back to YouTube's privacy-enhanced embed instead.")
        }
    }

    private var importedVideoGroups: [SettingsViewLogicV2.ImportedVideoGroupV2] {
        SettingsViewLogicV2.importedVideoGroups(
            importedVideos.map(ImportedVideoValueV2.init))
    }

    private func importedVideoRow(_ video: ImportedVideoValueV2) -> some View {
        HStack(spacing: 8) {
            Text(video.platform.label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title)
                    .font(.subheadline)
                    .lineLimit(2)
                if video.durationSec > 0,
                   let label = OnDemandFormatV2.durationLabel(seconds: video.durationSec) {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                playingImportedVideo = video
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(role: .destructive) {
                Task { await services.imports.delete(key: video.key) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    /// Import the pasted YouTube / Vimeo URL. Metadata
    /// comes from the platforms' public oEmbed endpoints
    /// and playlist pages — no API key, no sign-in. A
    /// failure is reported plainly (v1's wording).
    private func importVideo() {
        let pasted = videoImportURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else { return }
        isImportingVideo = true
        videoImportMessage = nil
        Task {
            do {
                let result = try await services.imports.importURL(pasted)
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

    /// Remove every video imported from one playlist.
    private func removeImportedPlaylist(key: String) {
        Task { await services.imports.deletePlaylist(playlistKey: key) }
    }

    private var guideSection: some View {
        Section("Guide") {
            // No Favorites toggle (Dec 10, 2026): Favorites
            // is a category in the Guide panel, and the
            // stored flag is simply that selection.
            Toggle("Only guide data", isOn: $onlyGuideData)
            Toggle("Show adult categories", isOn: $adultVisible)
                .disabled(activeProfileKind == ProfileKindV2.kids.rawValue)
            Toggle("Hide adult content in Recently Watched", isOn: $hideAdultInRecentlyWatched)
                .onChange(of: hideAdultInRecentlyWatched) { _, isOn in
                    // Turning it on cleans the lists it
                    // guards (Dec 19, 2026): the adult
                    // rows already recorded go with it.
                    if isOn {
                        _ = WatchHistoryV2.clearAdultEntries(
                            context: modelContext)
                    }
                }
            Text("While this is on, adult titles and channels are never added to Recently Watched or Continue Watching. Turning it on also removes the ones already there. Titles that were never recorded do not come back if you turn it off.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Picker("Country", selection: $defaultGuideCountry) {
                Text("All countries").tag("")
                Text("Unknown").tag("xx")
                ForEach(guideCountryCodes, id: \.self) { code in
                    Text(code.uppercased()).tag(code)
                }
            }
        }
    }

    /// Continue Watching's list (Dec 10, 2026, Eric:
    /// "we also need the ability to delete recently
    /// watched"): every resume entry, removable one by
    /// one or all at once. The rail's long-press already
    /// removed one; there was no list and no clear-all.
    /// Removing a title removes its saved place — they
    /// are the same record (WatchHistoryV2) — and the
    /// deletion syncs as a tombstone, so it does not
    /// come back from the TV.
    private var continueWatchingSection: some View {
        Section {
            if resumeRows.isEmpty {
                Text("Nothing in Continue Watching — films and shows you start will keep their place here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(resumeRows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title.isEmpty ? "Untitled title" : row.title)
                        Text(row.updatedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contextMenu {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            WatchHistoryV2.removeFilm(key: row.contentKey, context: modelContext)
                        }
                    }
                }
                .onDelete { offsets in
                    for key in offsets.map({ resumeRows[$0].contentKey }) {
                        WatchHistoryV2.removeFilm(key: key, context: modelContext)
                    }
                }
                Button("Clear Continue Watching", role: .destructive) {
                    showingClearContinueWatching = true
                }
            }
        } header: {
            Text("Continue Watching")
        } footer: {
            Text("Swipe left to remove one title, or clear them all. Removing a title also removes its saved place, on this device and — through sync — the other one. This is this profile's history only; favorites and your library stay.")
        }
        .confirmationDialog("Clear Continue Watching?", isPresented: $showingClearContinueWatching) {
            Button("Clear all", role: .destructive) {
                WatchHistoryV2.clearFilms(context: modelContext)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Removes every title from Continue Watching, with its saved place, here and on your other device. Channels, favorites and your library stay.")
        }
    }

    private var recentlyWatchedSection: some View {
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
                            WatchHistoryV2.removeChannel(
                                key: row.contentKey, context: modelContext)
                        }
                    }
                }
                .onDelete { offsets in
                    for key in offsets.map({ recentlyWatched[$0].contentKey }) {
                        WatchHistoryV2.removeChannel(key: key, context: modelContext)
                    }
                }
                Button("Clear all", role: .destructive) {
                    showingClearRecentlyWatched = true
                }
            }
        } header: {
            Text("Recently Watched")
        } footer: {
            Text("Swipe left on a channel to remove it, or clear the whole list. Removing one only removes it from this list — the channel, its playlist, and your favorites stay.")
        }
        .confirmationDialog("Clear Recently Watched?", isPresented: $showingClearRecentlyWatched) {
            Button("Clear all", role: .destructive) {
                WatchHistoryV2.clearChannels(context: modelContext)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Removes every channel from Recently Watched. The channels, their playlists, and your favorites stay.")
        }
    }

    // MARK: - Actions

    private func setAllSources(_ turnOn: Bool) {
        if let profile = activeProfile {
            ProfileStoreV2.setAllSourcesEnabled(
                turnOn,
                playlistSlugs: vodPlaylists.map(\.slug),
                sourceIds: archiveSources.map(\.id),
                profile: profile, context: modelContext)
        } else {
            for playlist in vodPlaylists { playlist.isEnabled = turnOn }
            for source in archiveSources { source.isEnabled = turnOn }
            try? modelContext.save()
        }
    }

    /// Load every switched-on On Demand source that has no
    /// stored titles, and say what loaded and what failed.
    /// Playlists go through the shared GuideLoadRunner (the
    /// same flow the Guide and On Demand run); Archive /
    /// API sources through ArchiveSourceService. A film
    /// load that stored titles is followed by a dedupe
    /// pass, as on the On Demand tab.
    private func loadMissingTitles() async {
        guard !isLoadingMissingTitles else { return }
        isLoadingMissingTitles = true
        defer { isLoadingMissingTitles = false }
        let playlistTargets = unloadedEnabledVodPlaylists
        let archiveTargets = unloadedEnabledSources
        var loaded = 0
        var failed: [String] = []

        if !playlistTargets.isEmpty {
            services.runner.refreshAll(targets: playlistTargets)
            await services.runner.waitForCurrentJob()
            // The runner stamps each row: a success clears
            // its error, a failure records it — so the rows
            // themselves now say what happened.
            let counts = await services.catalog.counts()
            catalogCounts = counts
            for playlist in playlistTargets {
                if let error = playlist.lastFetchError {
                    failed.append("\(playlist.name): \(error)")
                } else {
                    loaded += counts.titleCounts[playlist.slug] ?? 0
                }
            }
        }
        for source in archiveTargets {
            services.center.report(
                slug: source.id,
                progress: SourceLoadProgressV2(stage: .loadingChannels))
            do {
                let result = try await services.archive.refresh(spec: ArchiveSourceSpecV2(source))
                loaded += result.resolvedCount
            } catch {
                failed.append("\(source.name): \(error.localizedDescription)")
            }
            services.center.finish(slug: source.id)
        }
        if !playlistTargets.isEmpty || !archiveTargets.isEmpty {
            _ = await services.dedupe.run()
            catalogCounts = await services.catalog.counts()
        }
        loadMissingMessage = SettingsViewLogicV2.loadMissingMessage(loaded: loaded, failed: failed)
    }

    private func deletePlaylists(_ toDelete: [PlaylistV2]) {
        let admin = services.admin
        let slugs = toDelete.map(\.slug)
        for playlist in toDelete {
            KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
            modelContext.delete(playlist)
        }
        try? modelContext.save()
        ICloudSettingsSync.shared.pushSoon()
        Task {
            for slug in slugs {
                _ = await admin.purgePlaylist(slug: slug)
            }
        }
    }



    private func deleteArchiveSources(_ toDelete: [OnDemandSourceV2]) {
        let admin = services.admin
        let ids = toDelete.map(\.id)
        for source in toDelete {
            modelContext.delete(source)
        }
        try? modelContext.save()
        ICloudSettingsSync.shared.pushSoon()
        Task {
            for id in ids {
                _ = await admin.purgeFilmSources(slug: id)
            }
        }
    }

    private func changeProfilePin(to pin: String) {
        guard let profile = activeProfile else { return }
        guard pin.isEmpty || ProfilePinV2.isValidShape(pin) else {
            profilePinMessage = "A profile PIN is exactly 4 digits."
            return
        }
        if profile.settings.isPinLocked,
           !ProfilePinV2.verify(pin: currentPinEntry,
                                record: profile.settings.accessPinRecord),
           !(ParentPinV2.isSet && ParentPinV2.verify(currentPinEntry)) {
            profilePinMessage = "That PIN didn't match the profile or parent PIN."
            return
        }
        var settings = profile.settings
        settings.accessPinRecord = ProfilePinV2.record(pin: pin)
        profile.settings = settings
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        profilePinMessage = pin.isEmpty ? "Profile PIN removed." : "Profile PIN saved."
    }

    private func renameProfile() {
        let name = renameName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let profile = activeProfile else { return }
        profile.name = name
        try? modelContext.save()
        renameName = ""
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    private var deleteRequirement: ProfilePinV2.Requirement {
        guard let profile = activeProfile else { return .none }
        return ProfilePinV2.deleteRequirement(
            kind: profile.settings.kind,
            targetLocked: profile.settings.isPinLocked,
            parentPinSet: ParentPinV2.isSet)
    }

    private func deleteActiveProfile() {
        guard let profile = activeProfile else { return }
        if let paused = deletePinPausedUntil, paused > Date() {
            profilePinMessage = "Too many wrong PINs. Wait a few seconds and try again."
            return
        }
        guard ProfilePinV2.deleteAllows(
            deleteRequirement,
            profilePinMatches: ProfilePinV2.verify(
                pin: deletePinEntry, record: profile.settings.accessPinRecord),
            parentPinMatches: ParentPinV2.isSet
                && ParentPinV2.verify(deletePinEntry))
        else {
            deletePinAttempts += 1
            let pause = ProfilePinV2.pauseSeconds(wrongAttempts: deletePinAttempts)
            if pause > 0 {
                deletePinPausedUntil = Date().addingTimeInterval(Double(pause))
                deletePinAttempts = 0
            }
            deletePinEntry = ""
            profilePinMessage = "That PIN didn't match, so the profile was not deleted."
            return
        }
        deletePinEntry = ""; deletePinAttempts = 0
        ProfileStoreV2.deleteProfile(profile, profiles: profiles, context: modelContext)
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
            let summary = ConfigImportV2.importConfig(
                config,
                existingPlaylists: playlists,
                existingSources: archiveSources,
                context: modelContext)
            importMessage = summary.message
        } catch {
            importMessage = "Couldn't import that file: \(error.localizedDescription)"
        }
    }

    private func exportConfig() {
        let result = ConfigExportV2.build(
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
        exportMessage = ConfigExportV2.message(for: result)
        showingExporter = true
    }

    /// Save the pasted key to the Keychain, then ask TMDB
    /// whether it is accepted — a saved key is not proof
    /// of a working one. (v1's saveTmdbKey; since M9 the
    /// check is the v2 service's own — an uncached
    /// /configuration call that reads the key from the
    /// Keychain at request time and touches no store.)
    private func saveTmdbKey() {
        KeychainHelper.tmdbAPIKey = tmdbKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        tmdbSavedLastFour = KeychainHelper.tmdbAPIKeyLastFour
        tmdbKeyInput = ""
        tmdbKeyValid = nil
        isVerifyingKey = true
        tmdbKeyStatus = "Checking key with TMDB…"
        Task {
            let error = await services.tmdb.checkKey()
            isVerifyingKey = false
            if let error {
                tmdbKeyValid = false
                tmdbKeyStatus = error.localizedDescription
            } else {
                tmdbKeyValid = true
                tmdbKeyStatus = "TMDB accepted this key."
                // A key saved from this screen: the Watch
                // providers sections below can load now.
                providersLoaded = false
                await loadWatchProviders()
            }
        }
    }
}

// MARK: - Share sheet (moved from v1's ConfigExport.swift at M10)

/// The iOS share sheet (UIActivityViewController) as a SwiftUI
/// sheet: no ShareLink item exists until Export builds the file,
/// so the sheet is driven by a button tap, not by a link. The
/// file URL points at the temp playlists.json Export wrote; the
/// sheet offers Save to Files, Copy, AirDrop, and the rest.
struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#endif // os(iOS)
