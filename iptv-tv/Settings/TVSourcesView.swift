// TVSourcesView.swift
//
// Settings → Sources on the Apple TV — M11d of the
// rebuild (docs/REBUILD.md B.7). The list of sources
// itself: every playlist and On Demand source in the
// TV's own store, each row saying what it is, what it
// holds and whether it is healthy, Select opening its
// detail screen (TVSourceDetailViews) where everything
// about it is managed. A long list of SOURCES is fine
// at ten feet; what the redesign killed was a long
// list of unrelated options, so samples and the
// never-imported catalogue are sub-screens and the
// only actions on this screen are the everyday ones:
// load what is missing, add a source, switch the On
// Demand set on or off.
//
// Counts: channels from SourceAdminService's counted
// fetches, titles from FilmCatalogService.counts() —
// the title count M11c's read-only rows never had —
// both awaited at a load boundary keyed by the source
// stamps (the iPhone's counts signature) and held in
// state. No catalog @Query, nothing catalog-scale in a
// body (B.3/B.4; Settings was v1's hang site).
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVSourcesView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @EnvironmentObject private var signals: TVLoadSignals
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    let container: ModelContainer

    @State private var showingAddSource = false
    @State private var channelCounts: SourceChannelCounts?
    @State private var catalogCounts: FilmCatalogCounts?
    @State private var isLoadingMissing = false
    @State private var loadMissingMessage: String?
    @State private var isSeedingSamples = false
    @State private var sampleSeedMessage: String?

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var livePlaylists: [PlaylistV2] { playlists.filter { $0.kind.isLive } }
    private var vodPlaylists: [PlaylistV2] { playlists.filter { $0.kind.isVod } }

    private func playlistEnabled(_ playlist: PlaylistV2) -> Bool {
        ProfileStoreV2.isPlaylistEnabled(playlist, profile: activeProfile)
    }

    private func sourceEnabled(_ source: OnDemandSourceV2) -> Bool {
        ProfileStoreV2.isSourceEnabled(source, profile: activeProfile)
    }

    /// The counts pass's boundary: the source set, each
    /// source's last-load stamp, and the load-finish
    /// epoch (a finished flow stamps rows, but a purge
    /// or a dedupe moves counts without a stamp).
    /// Deliberately NOT the load-progress tick — counts
    /// do not re-scan while a load is still landing.
    private var countsKey: String {
        "\(signals.refreshEpoch)|" + SettingsViewLogicV2.countsSignature(
            playlists: playlists.map { ($0.slug, $0.lastFetchedAt) },
            sources: archiveSources.map { ($0.id, $0.lastFetchedAt) })
    }

    private var missingKnown: [KnownOnDemandSources.Entry] {
        SettingsViewLogicV2.missingKnownEntries(
            existingIds: Set(archiveSources.map(\.id)))
    }

    private var unloadedVod: [PlaylistV2] {
        let ids = Set(SettingsViewLogicV2.unloadedEnabledIds(
            entries: vodPlaylists.map { ($0.slug, playlistEnabled($0)) },
            counts: catalogCounts?.titleCounts))
        return vodPlaylists.filter { ids.contains($0.slug) }
    }

    private var unloadedArchive: [OnDemandSourceV2] {
        let ids = Set(SettingsViewLogicV2.unloadedEnabledIds(
            entries: archiveSources.map { ($0.id, sourceEnabled($0)) },
            counts: catalogCounts?.titleCounts))
        return archiveSources.filter { ids.contains($0.id) }
    }

    var body: some View {
        List {
            // In a kid's own session (Settings unlocked by
            // a parent), Sources is the kid-content home
            // (Eric, Dec 13, 2026): one row into the same
            // management view the Profiles screen opens.
            if let activeProfile, activeProfile.settings.kind == .kids {
                Section("Sources & content for \(activeProfile.name)") {
                    TVSettingsSubRow(
                        title: "Content for \(activeProfile.name)",
                        subtitle: KidsApprovalLogicV2.countsLine(
                            titles: activeProfile.settings.approvedFilmKeys.count,
                            channels: activeProfile.settings.approvedChannelKeys.count)
                            + " — add or remove, by title, category or rating") {
                        List { KidsApprovedContentViewV2(profile: activeProfile) }
                            .navigationTitle("Content for \(activeProfile.name)")
                    }
                    Text("The switches in this screen are \(activeProfile.name)'s: a source off here is off for \(activeProfile.name) only.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if !unloadedVod.isEmpty || !unloadedArchive.isEmpty {
                Section("Missing titles") {
                    Button(isLoadingMissing ? "Loading missing titles…" : "Load missing titles") {
                        Task { await loadMissingTitles() }
                    }
                    .disabled(isLoadingMissing)
                    if let loadMissingMessage {
                        Text(loadMissingMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // Add/import first (Dec 11, 2026): buried under
            // every source row, it was a long remote scroll
            // to the thing people open Sources to do.
            Section("Add sources") {
                Button("Add source") { showingAddSource = true }
                TVSettingsSubRow(title: "Sample sources",
                                 subtitle: "Free playlists and the Internet Archive, one at a time") {
                    TVSampleSourcesView(container: container)
                }
                if !missingKnown.isEmpty {
                    TVSettingsSubRow(title: "Not imported yet",
                                     subtitle: "\(missingKnown.count) On Demand sources from the web app") {
                        TVNotImportedView()
                    }
                }
                TVSettingsSubRow(title: "Import config",
                                 subtitle: "Every playlist and source from one address — the fast way to set this TV up") {
                    TVConfigImportView(container: container)
                }
            }
            Section("Live TV playlists") {
                if livePlaylists.isEmpty {
                    Text("No live playlists yet. Add one below, load a sample, or import a config in Data.")
                        .foregroundStyle(.secondary)
                    loadSamplesRows
                }
                ForEach(livePlaylists) { playlist in
                    playlistRow(playlist)
                }
            }
            Section("On Demand sources") {
                if vodPlaylists.isEmpty && archiveSources.isEmpty {
                    Text("No On Demand sources yet. Add one by URL, load a sample, or import a config in Data.")
                        .foregroundStyle(.secondary)
                    loadSamplesRows
                } else {
                    let on = SettingsViewLogicV2.enabledCount(
                        vodPlaylistStates: vodPlaylists.map(playlistEnabled),
                        archiveStates: archiveSources.map(sourceEnabled))
                    let allOn = SettingsViewLogicV2.allSourcesOn(
                        vodPlaylistStates: vodPlaylists.map(playlistEnabled),
                        archiveStates: archiveSources.map(sourceEnabled))
                    Button("\(on) of \(vodPlaylists.count + archiveSources.count) on — turn all \(allOn ? "off" : "on")") {
                        setAllOnDemand(!allOn)
                    }
                }
                ForEach(vodPlaylists) { playlist in
                    playlistRow(playlist)
                }
                ForEach(archiveSources) { source in
                    archiveRow(source)
                }
            }
        }
        .navigationTitle("Sources")
        .sheet(isPresented: $showingAddSource) { TVAddSourceView() }
        .task(id: countsKey) {
            let slugs = playlists.map(\.slug)
            if !slugs.isEmpty {
                channelCounts = await SourceAdminService(container: container)
                    .channelCounts(slugs: slugs)
            } else {
                channelCounts = nil
            }
            guard !Task.isCancelled else { return }
            catalogCounts = await FilmCatalogService(container: container).counts()
        }
    }

    /// The iPhone Sources screen's loadSamplesRows, in
    /// the same two empty sections (Dec 10, 2026 parity):
    /// the TV's empty sections only pointed at samples in
    /// prose, with the button two screens away. The shared
    /// pair - Free-TV + the Internet Archive feature
    /// films, whichever is missing, on any install - and
    /// its one-line outcome. A just-inserted Free-TV loads
    /// through the runner (the TV empty states' rule); the
    /// Archive's titles stay with Load missing titles at
    /// the top of this screen, exactly as on iPhone.
    @ViewBuilder
    private var loadSamplesRows: some View {
        Button("Load sample sources") { loadSampleSources() }
            .disabled(isSeedingSamples)
        if let sampleSeedMessage {
            Text(sampleSeedMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func loadSampleSources() {
        guard !isSeedingSamples else { return }
        isSeedingSamples = true
        let container = container
        Task {
            let result = await SampleSeedService(container: container).loadSamples()
            sampleSeedMessage = result.message
            isSeedingSamples = false
            guard result.livePlaylist != .failed,
                  result.archiveSource != .failed else { return }
            ICloudSettingsSync.shared.pushSoon()
            if result.livePlaylist == .inserted {
                let slug = SampleSeedV2.livePlaylistSlug
                if let playlist = (try? modelContext.fetch(
                    FetchDescriptor<PlaylistV2>(
                        predicate: #Predicate { $0.slug == slug })))?.first {
                    runner.startLoad(for: [playlist], guideIsEmpty: false)
                }
            }
        }
    }

    // MARK: - Rows

    private func playlistRow(_ playlist: PlaylistV2) -> some View {
        NavigationLink {
            TVPlaylistDetailView(
                playlist: playlist, container: container,
                channelCount: channelCounts?.countsBySlug[playlist.slug],
                titleCount: catalogCounts?.titleCounts[playlist.slug])
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.title3)
                    .bold()
                Text(playlistStatus(playlist))
                    .font(.callout)
                    .foregroundStyle(playlist.lastFetchError == nil
                                     ? Color.secondary : Color.red)
                    .lineLimit(2)
            }
            .padding(.vertical, 6)
        }
    }

    /// Kind · counts · sign-in · VPN · off · load state,
    /// in that order — what it is before what is wrong,
    /// and the failure plainly when there is one.
    private func playlistStatus(_ playlist: PlaylistV2) -> String {
        var parts = [playlist.kind.label]
        if let counts = SettingsStatusLogicV2.countsText(
            isLive: playlist.kind.isLive, isVod: playlist.kind.isVod,
            channels: channelCounts?.countsBySlug[playlist.slug],
            titles: catalogCounts?.titleCounts[playlist.slug]) {
            parts.append(counts)
        }
        if playlist.authKind != .none {
            parts.append("Sign-in saved: \(playlist.authKind.label)")
        }
        if playlist.vpnOnly { parts.append("VPN only") }
        if !playlistEnabled(playlist) { parts.append("Off") }
        if center.progress(for: playlist.slug) != nil {
            parts.append("Loading…")
        } else if let state = SettingsStatusLogicV2.loadStateText(
            lastFetchedAt: playlist.lastFetchedAt,
            lastFetchError: playlist.lastFetchError) {
            parts.append(state)
        }
        return parts.joined(separator: " · ")
    }

    private func archiveRow(_ source: OnDemandSourceV2) -> some View {
        NavigationLink {
            TVOnDemandSourceDetailView(
                source: source, container: container,
                titleCount: catalogCounts?.titleCounts[source.id])
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(source.name)
                    .font(.title3)
                    .bold()
                Text(archiveStatus(source))
                    .font(.callout)
                    .foregroundStyle(source.lastFetchError == nil
                                     ? Color.secondary : Color.red)
                    .lineLimit(2)
            }
            .padding(.vertical, 6)
        }
    }

    private func archiveStatus(_ source: OnDemandSourceV2) -> String {
        var parts = [source.kindLabel]
        if let titles = catalogCounts?.titleCounts[source.id] {
            parts.append(SettingsViewLogicV2.titlesText(titles))
        }
        if !sourceEnabled(source) { parts.append("Off") }
        if center.progress(for: source.id) != nil {
            parts.append("Loading…")
        } else if let state = SettingsStatusLogicV2.loadStateText(
            lastFetchedAt: source.lastFetchedAt,
            lastFetchError: source.lastFetchError) {
            parts.append(state)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Actions

    private func setAllOnDemand(_ turnOn: Bool) {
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

    /// Load every switched-on On Demand source with no
    /// stored titles — the iPhone flow, through the same
    /// runner and Archive service, dedupe behind it.
    private func loadMissingTitles() async {
        guard !isLoadingMissing else { return }
        isLoadingMissing = true
        defer { isLoadingMissing = false }
        let playlistTargets = unloadedVod
        let archiveTargets = unloadedArchive
        var loaded = 0
        var failed: [String] = []
        if !playlistTargets.isEmpty {
            runner.refreshAll(targets: playlistTargets)
            await runner.waitForCurrentJob()
            let counts = await FilmCatalogService(container: container).counts()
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
            center.report(slug: source.id,
                          progress: SourceLoadProgressV2(stage: .loadingChannels))
            do {
                let result = try await ArchiveSourceService(container: container)
                    .refresh(spec: ArchiveSourceSpecV2(source))
                loaded += result.resolvedCount
            } catch {
                failed.append("\(source.name): \(error.localizedDescription)")
            }
            center.finish(slug: source.id)
        }
        if !playlistTargets.isEmpty || !archiveTargets.isEmpty {
            let dedupe = await DedupeService(container: container).run()
            FilmDedupeCompletionV2.shared.record(outcome: dedupe)
            catalogCounts = await FilmCatalogService(container: container).counts()
        }
        loadMissingMessage = SettingsViewLogicV2.loadMissingMessage(
            loaded: loaded, failed: failed)
    }
}

// MARK: - Sample sources

/// Every source from the web app (SampleCatalogueV2),
/// grouped so fifty rows are browsable with a remote:
/// FAST, aggregators, On Demand, Adult (18+) — one
/// sub-screen each, each row loading only itself
/// through the shared service and then the same loaders
/// an added source uses.
struct TVSampleSourcesView: View {
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    let container: ModelContainer

    var body: some View {
        List {
            Section {
                ForEach(SampleGroupV2.allCases, id: \.self) { group in
                    TVSettingsSubRow(
                        title: group.title,
                        subtitle: "\(SampleCatalogueV2.entries(in: group).count) sources · \(loadedCount(group)) loaded — \(group.subtitle)") {
                        TVSampleGroupView(group: group, container: container)
                    }
                }
            } footer: {
                Text("Free sources for trying the app, loaded one at a time — counts are from when each was checked, and a list being up does not promise every channel plays. They are ordinary sources once loaded: switch them off or remove them on their detail screens.")
            }
        }
        .navigationTitle("Sample sources")
    }

    private func loadedCount(_ group: SampleGroupV2) -> Int {
        SampleCatalogueV2.entries(in: group).filter {
            $0.isPresent(playlistSlugs: Set(playlists.map(\.slug)),
                         playlistURLs: Set(playlists.map(\.url)),
                         sourceIds: Set(archiveSources.map(\.id)))
        }.count
    }
}

struct TVSampleGroupView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]

    let group: SampleGroupV2
    let container: ModelContainer
    @State private var sampleMessage: String?
    /// The row loading right now. The iPhone disables its
    /// sample buttons in flight (isSeedingSamples); the TV
    /// had no guard at all, so a double Select could start
    /// two Archive refreshes of one source - idempotent
    /// rows, but two fetches of 30k films racing one store.
    @State private var loadingEntryId: String?

    var body: some View {
        List {
            Section {
                ForEach(SampleCatalogueV2.entries(in: group)) { entry in
                    sampleRow(entry)
                }
                if let sampleMessage {
                    Text(sampleMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text(group == .adult
                     ? "Adult sources, opt-in only. The Guide's adult filter (Settings → Guide & On Demand → Guide filters) still governs whether their channels show."
                     : "Loaded one at a time. A loaded row opens the source itself — switch it off, refresh it, or remove it there.")
            }
        }
        .navigationTitle(group.title)
    }

    /// Load when absent; once loaded, a LINK to the
    /// source detail (static "Loaded" text was also the
    /// Menu-exits-the-app trap — Eric, Dec 10).
    @ViewBuilder
    private func sampleRow(_ entry: SampleCatalogueEntryV2) -> some View {
        if let playlist = playlists.first(where: {
            entry.isPlaylist && ($0.slug == entry.slug || $0.url == entry.url)
        }) {
            NavigationLink {
                TVPlaylistDetailView(playlist: playlist, container: container,
                                     channelCount: nil, titleCount: nil)
            } label: {
                sampleLabel(entry, trailing: "Loaded")
            }
        } else if let source = archiveSources.first(where: {
            $0.id == entry.knownSourceId
                || (entry.knownSourceId == "ia-feature"
                    && $0.id == SampleSeedV2.archiveSourceId)
        }) {
            NavigationLink {
                TVOnDemandSourceDetailView(source: source, container: container,
                                           titleCount: nil)
            } label: {
                sampleLabel(entry, trailing: "Loaded")
            }
        } else {
            HStack(spacing: 24) {
                sampleText(entry)
                Spacer()
                Button(loadingEntryId == entry.id ? "Loading…" : "Load") {
                    load(entry)
                }
                // The loading row itself stays focusable
                // (its tap is a guarded no-op): disabling
                // every row would leave an all-unloaded
                // group with nothing to focus mid-load.
                .disabled(loadingEntryId != nil && loadingEntryId != entry.id)
            }
            .padding(.vertical, 8)
        }
    }

    private func sampleLabel(_ entry: SampleCatalogueEntryV2, trailing: String) -> some View {
        HStack(spacing: 24) {
            sampleText(entry)
            Spacer()
            Text(trailing).foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private func sampleText(_ entry: SampleCatalogueEntryV2) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.label)
                .font(.title3)
                .bold()
            Text(entry.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func load(_ entry: SampleCatalogueEntryV2) {
        guard loadingEntryId == nil else { return }
        loadingEntryId = entry.id
        let container = container
        Task {
            defer { loadingEntryId = nil }
            let outcome = await SampleSeedService(container: container)
                .loadCatalogue(entry)
            guard outcome != .failed else {
                sampleMessage = "\(entry.label) couldn't be added. Try again."
                return
            }
            sampleMessage = "\(entry.label) added — loading it now."
            ICloudSettingsSync.shared.pushSoon()
            if entry.isPlaylist {
                let slug = entry.slug
                guard let playlist = (try? modelContext.fetch(FetchDescriptor<PlaylistV2>(
                    predicate: #Predicate { $0.slug == slug })))?.first
                else { return }
                runner.startLoad(for: [playlist], guideIsEmpty: false)
            } else if let knownId = entry.knownSourceId,
                      let source = (try? modelContext.fetch(FetchDescriptor<OnDemandSourceV2>(
                        predicate: #Predicate { $0.id == knownId })))?.first {
                center.report(slug: source.id,
                              progress: SourceLoadProgressV2(stage: .loadingChannels))
                do {
                    let result = try await ArchiveSourceService(container: container)
                        .refresh(spec: ArchiveSourceSpecV2(source))
                    center.finish(slug: source.id)
                    if result.resolvedCount > 0 {
                        let dedupe = await DedupeService(container: container).run()
                        FilmDedupeCompletionV2.shared.record(outcome: dedupe)
                    }
                    sampleMessage = "\(entry.label) loaded — \(result.resolvedCount) new titles in On Demand."
                } catch {
                    center.finish(slug: source.id)
                    sampleMessage = "\(entry.label) was added, but its titles could not load: \(error.localizedDescription) Load missing titles in Sources will try again."
                }
            }
        }
    }
}

// MARK: - Not imported yet

/// The web app's On Demand sources this TV has never
/// imported, each with its Add — the iPhone catalogue
/// (KnownOnDemandSources), which the TV never showed:
/// without a config import there was no way to reach
/// these ten from the couch at all.
struct TVNotImportedView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @State private var message: String?

    private var missing: [KnownOnDemandSources.Entry] {
        SettingsViewLogicV2.missingKnownEntries(
            existingIds: Set(archiveSources.map(\.id)))
    }

    var body: some View {
        List {
            Section {
                if missing.isEmpty {
                    TVInfoRow(text: "Every known On Demand source is on this TV.")
                }
                ForEach(missing) { entry in
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.name)
                                .font(.title3)
                            Text("\(entry.kindLabel) · Not imported yet")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add") {
                            modelContext.insert(SettingsViewLogicV2.makeSourceV2(from: entry))
                            try? modelContext.save()
                            message = "“\(entry.name)” added and switched on. Load missing titles in Sources fetches its titles."
                        }
                    }
                    .padding(.vertical, 6)
                }
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("The web app's Archive and NASA sources. Adding one switches it on; nothing downloads until you load its titles.")
            }
        }
        .navigationTitle("Not imported yet")
    }
}

#endif // os(tvOS)
