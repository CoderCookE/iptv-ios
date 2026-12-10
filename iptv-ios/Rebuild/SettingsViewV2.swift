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
        Group {
            if let services {
                SettingsContentViewV2(services: services)
            } else {
                ProgressView()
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
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse) private var recentlyWatched: [RecentlyWatchedV2]
    @Query(sort: \ImportedVideoV2.importedAt) private var importedVideos: [ImportedVideoV2]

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
    @State private var showingClearRecentlyWatched = false
    @State private var showingAddProfile = false
    @State private var newProfileName = ""
    @State private var showingRenameProfile = false
    @State private var renameName = ""
    @State private var showingDeleteProfile = false

    @State private var isLoadingMissingTitles = false
    @State private var loadMissingMessage: String?
    /// The Load sample sources button's answer (the
    /// per-sample result's one line), in the same idiom
    /// as the import/export messages below.
    @State private var sampleSeedMessage: String?
    @State private var isSeedingSamples = false

    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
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
            progress: center.progress(for: playlist.slug))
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

    private func liveSubtitle(for playlist: PlaylistV2) -> String {
        SettingsViewLogicV2.liveSubtitle(
            kindLabel: playlist.kind.label,
            authKindLabel: playlist.authKind == .none ? nil : playlist.authKind.label,
            loadLabel: SourceLoadPresentationV2.label(for: loadSnapshot(for: playlist), isVod: false),
            vpnFragment: vpnFragment(for: playlist),
            isEnabled: playlistEnabled(playlist))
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
            Toggle("", isOn: sourceEnabledBinding(for: source))
                .labelsHidden()
        }
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            List {
                onDemandSourcesSections
                missingTitlesSection
                livePlaylistsSection
                sampleSourcesSection
                profileSection
                syncSection
                vpnSection
                tmdbKeySection
                onDemandTogglesSection
                genreRailsSection
                decadeRailsSection
                curatedRailsSection
                filmDetailsSection
                watchProvidersSections
                tmdbCacheSection
                importedVideosSection
                guideSection
                recentlyWatchedSection

                Section("About") {
                    Text("A private TV guide and player. It ships with no channels or films — you add your own playlists. Your playlists, favorites, and watch history stay on this device.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .task(id: countsSignature) {
                catalogCounts = await services.catalog.counts()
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
            .sheet(item: $playingImportedVideo) { video in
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
                        runner: services.runner, admin: services.admin
                    ) {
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

    // MARK: - Sections

    @ViewBuilder
    private var onDemandSourcesSections: some View {
        if vodPlaylists.isEmpty && archiveSources.isEmpty {
            Section {
                Text("No On Demand sources yet. Import the config file below, or add one by URL.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Add VOD playlist") {
                    addPlaylistKind = .vod
                    showingAddPlaylist = true
                }
                loadSamplesRows
                importExportRows
            } header: {
                Text("On Demand sources")
            } footer: {
                Text("One toggle per source. Turning a source off removes its titles from the grid, rails, search, Continue Watching, and counts; turning it back on restores them without re-downloading. A playlist marked Live + On Demand appears in both lists and has one switch — turning it off here hides it from the Guide and On Demand too. Copy config/playlists.json from the IPTV web app repo (CoderCookE/iptv) to this phone, then import it here — it holds the web app's playlists plus the 13 On Demand sources. Nothing is bundled in the app itself. A config file can carry an \"auth\" block per playlist (username + password, or a bearer <redacted>): on import those credentials are moved to the Keychain and never stored in the app's data. The file itself is plain text, so delete it from the phone after importing.")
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
                importExportRows
            } header: {
                Text("On Demand sources")
            } footer: {
                Text("One toggle per source. Turning a source off removes its titles from the grid, rails, search, Continue Watching, and counts; turning it back on restores them without re-downloading. A playlist marked Live + On Demand appears in both lists and has one switch — turning it off here hides it from the Guide and On Demand too. Copy config/playlists.json from the IPTV web app repo (CoderCookE/iptv) to this phone, then import it here — it holds the web app's playlists plus the 13 On Demand sources. Nothing is bundled in the app itself. A config file can carry an \"auth\" block per playlist (username + password, or a bearer <redacted>): on import those credentials are moved to the Keychain and never stored in the app's data. The file itself is plain text, so delete it from the phone after importing.")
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
                    .onDelete { offsets in
                        deleteArchiveSources(offsets.map { archiveCollections[$0] })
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
                    .onDelete { offsets in
                        deleteArchiveSources(offsets.map { apiSources[$0] })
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
                    .onDelete { offsets in
                        deleteArchiveSources(offsets.map { otherArchiveSources[$0] })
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
    private var sampleSourcesSection: some View {
        Section {
            ForEach(SampleSourceV2.allCases, id: \.self) { sample in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sample.label)
                        Text(sample.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if samplePresent(sample) {
                        Text("Loaded")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Load") {
                            Task { await loadSample(sample) }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isSeedingSamples)
                    }
                }
            }
            if let sampleSeedMessage {
                Text(sampleSeedMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Sample sources")
        } footer: {
            Text("Free sample playlists for trying the app, loaded one at a time. They are ordinary sources once loaded — switch them off or delete them like any other.")
        }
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

    @ViewBuilder
    private var importExportRows: some View {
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
    }

    @ViewBuilder
    private var missingTitlesSection: some View {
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
                            modelContext.insert(SettingsViewLogicV2.makeSourceV2(from: entry))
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
    }

    private var profileSection: some View {
        Section("Profile") {
            Picker("Profile", selection: Binding(
                get: { activeProfile?.id ?? "" },
                set: { id in
                    if let target = profiles.first(where: { $0.id == id }) {
                        ProfileStoreV2.switchProfile(to: target, profiles: profiles, context: modelContext)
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
    @ViewBuilder
    private var watchProvidersSections: some View {
        if tmdbSavedLastFour == nil {
            Section("Watch providers") {
                Text("Add a TMDB API key in the TMDB API key section at the top of Settings to load the provider list. Providers you turn off never appear in film details.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else if !providersLoaded {
            Section("Watch providers") {
                ProgressView("Loading providers…")
            }
        } else if providerGroups.isEmpty {
            Section("Watch providers") {
                Text(providersError ?? "TMDB returned no providers.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(providerGroups) { group in
                Section {
                    ForEach(group.rows) { row in
                        Toggle(row.name, isOn: providerEnabledBinding(for: row))
                    }
                } header: {
                    HStack {
                        Text(group.category.rawValue)
                        Spacer()
                        Button(group.allOn ? "All off" : "All on") {
                            setProviderGroup(group, on: !group.allOn)
                        }
                        .font(.subheadline)
                    }
                }
            }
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
            Text("Deletes the saved TMDB details, Where to watch, recommendations, trending, search results, and provider list. The next time a film is opened the app fetches them again. The TMDB API key, favourites, playlists, and resume positions are not touched.")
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
            Toggle("Favorites only", isOn: $favoritesOnly)
            Toggle("Only guide data", isOn: $onlyGuideData)
            Toggle("Show adult playlists", isOn: $adultVisible)
            Picker("Country", selection: $defaultGuideCountry) {
                Text("All countries").tag("")
                Text("Unknown").tag("xx")
                ForEach(guideCountryCodes, id: \.self) { code in
                    Text(code.uppercased()).tag(code)
                }
            }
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
                            modelContext.delete(row)
                            try? modelContext.save()
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets {
                        modelContext.delete(recentlyWatched[index])
                    }
                    try? modelContext.save()
                }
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
                for row in recentlyWatched {
                    modelContext.delete(row)
                }
                try? modelContext.save()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Removes every channel from Recently Watched. The channels, their playlists, and your favourites stay.")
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
        Task {
            for slug in slugs {
                _ = await admin.purgePlaylist(slug: slug)
            }
        }
    }

    private func deleteLivePlaylists(at offsets: IndexSet) {
        deletePlaylists(offsets.map { livePlaylists[$0] })
    }

    private func deleteVodPlaylists(at offsets: IndexSet) {
        deletePlaylists(offsets.map { vodPlaylists[$0] })
    }

    private func deleteArchiveSources(_ toDelete: [OnDemandSourceV2]) {
        let admin = services.admin
        let ids = toDelete.map(\.id)
        for source in toDelete {
            modelContext.delete(source)
        }
        try? modelContext.save()
        Task {
            for id in ids {
                _ = await admin.purgeFilmSources(slug: id)
            }
        }
    }

    private func addProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let profile = ViewingProfileV2(name: name)
        profile.settings = ProfileStoreV2.snapshotCurrentSettings(preserving: activeProfile)
        modelContext.insert(profile)
        try? modelContext.save()
        newProfileName = ""
        ProfileStoreV2.switchProfile(to: profile, profiles: profiles + [profile], context: modelContext)
    }

    private func renameProfile() {
        let name = renameName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let profile = activeProfile else { return }
        profile.name = name
        try? modelContext.save()
        renameName = ""
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    private func deleteActiveProfile() {
        guard let profile = activeProfile else { return }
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
