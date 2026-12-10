// TVSettingsView.swift
//
// The Apple TV Settings tab — M11a of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan).
//
// M11a ABSORBS, it does not redesign: this tab is the
// M10 Guide's Sources sheet and Add source form given a
// permanent home, behaviour unchanged — every playlist
// in the TV's own store with its kind, stored channel
// count, load state and a Remove action (the M6 cascade
// through SourceAdminService plus the Keychain secret),
// the sample list's live rows, and the minimal Add
// source form (name + URL + type, no sign-in yet). The
// full source surface — playlist detail, enable/disable,
// per-playlist header-override editing, Guide defaults,
// config import — is M11d, and sign-in is M11e; the
// copy below says what is still iPhone-only rather than
// pretending this tab is finished.
//
// One change is not cosmetic: the per-source channel
// count. The sheet @Query'd every ChannelV2 in the store
// and tallied rows in the view body — catalog scale in a
// getter, the B.3/B.4 shape. Counts now come from
// SourceAdminService.channelCounts (an indexed
// fetchCount per slug in the background actor), refetched
// when the slug list or a load signal moves, and a row
// shows no count at all until the first result lands
// (never a made-up zero).
//
// Focus: a plain List of focusable buttons — up/down
// walks it, Remove and Load are the stops, Menu returns
// to the tab bar. No custom focus handling to trap the
// remote in.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var signals: TVLoadSignals
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @EnvironmentObject private var center: GuideLoadCenter

    /// The TV store, for the services (counts, the delete
    /// cascade, samples).
    let container: ModelContainer

    @State private var showingAddSource = false
    @State private var sampleMessage: String?
    /// Stored channels per slug, nil until the first
    /// counted fetch lands.
    @State private var channelCounts: SourceChannelCounts?

    /// What the counts are built from: the slugs on
    /// screen and the load signals (a finished load or a
    /// landed playlist is exactly when a count can have
    /// moved). Cheap to compute; the fetch runs only when
    /// it changes.
    private var countsKey: String {
        "\(signals.refreshEpoch)|\(signals.loadProgressTick)|"
            + playlists.map(\.slug).joined(separator: ",")
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Sources") {
                    if playlists.isEmpty {
                        Text("No sources added yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(playlists) { playlist in
                        sourceRow(playlist)
                    }
                    Button("Add source") { showingAddSource = true }
                }
                if !archiveSources.isEmpty {
                    Section("On Demand sources") {
                        ForEach(archiveSources) { source in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(source.name)
                                    .font(.title3)
                                    .bold()
                                if let error = source.lastFetchError {
                                    Text(error)
                                        .font(.callout)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                } else if source.lastFetchedAt == nil {
                                    Text("Not loaded yet — the On Demand tab offers the load")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Loaded")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                    }
                }
                Section("Sample sources") {
                    // All three samples since M11c: the Archive
                    // row joined with the tab that can show it.
                    ForEach(SampleSourceV2.allCases, id: \.self) { sample in
                        sampleRow(sample)
                    }
                    if let sampleMessage {
                        Text(sampleMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("About") {
                    Text(RebuildInfo.versionLabel)
                        .foregroundStyle(.secondary)
                    Text("This Apple TV keeps its own sources — the iPhone's do not sync to it. Playlist detail, source switches and sign-in are iPhone / iPad-only for now.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showingAddSource) { TVAddSourceView() }
            .task(id: countsKey) {
                let slugs = playlists.map(\.slug)
                guard !slugs.isEmpty else {
                    channelCounts = nil
                    return
                }
                let result = await SourceAdminService(container: container)
                    .channelCounts(slugs: slugs)
                guard !Task.isCancelled else { return }
                channelCounts = result
            }
        }
    }

    private func sourceRow(_ playlist: PlaylistV2) -> some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.title3)
                    .bold()
                Text(sourceDetail(playlist))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let error = playlist.lastFetchError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if playlist.lastFetchedAt == nil {
                    Text("Not loaded yet")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Remove", role: .destructive) { remove(playlist) }
        }
        .padding(.vertical, 8)
    }

    /// Kind, stored count (only once counted — a row
    /// never invents a zero), and the VPN mark.
    private func sourceDetail(_ playlist: PlaylistV2) -> String {
        var parts = [kindLabel(playlist.kind)]
        // A VOD-only source has no channels to count;
        // "0 channels" beside a loaded film playlist is
        // a false alarm (its title count is M11d's
        // source detail).
        if playlist.kind.isLive,
           let count = channelCounts?.countsBySlug[playlist.slug] {
            parts.append("\(count) channels")
        }
        if playlist.vpnOnly { parts.append("VPN only") }
        return parts.joined(separator: " · ")
    }

    private func sampleRow(_ sample: SampleSourceV2) -> some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(sample.label)
                    .font(.title3)
                    .bold()
                Text(sample.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if sampleIsPresent(sample) {
                Text("Loaded")
                    .foregroundStyle(.secondary)
            } else {
                Button("Load") {
                    if sample == .archiveFilms {
                        loadArchiveSample()
                    } else {
                        loadLiveSample(sample)
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }

    private func sampleIsPresent(_ sample: SampleSourceV2) -> Bool {
        if let slug = sample.playlistSlug {
            return playlists.contains(where: { $0.slug == slug })
        }
        return archiveSources.contains(where: { $0.id == SampleSeedV2.archiveSourceId })
    }

    /// The Archive sample (M11c): insert through the
    /// shared per-sample service, then load its titles
    /// through ArchiveSourceService at once — an explicit
    /// Load is the user asking for exactly this source,
    /// so the On Demand tab's missing-load offer would
    /// only ask again. A dedupe pass follows new titles,
    /// and the outcome (or the failure) is said here.
    private func loadArchiveSample() {
        let container = container
        Task {
            let outcome = await SampleSeedService(container: container)
                .loadSample(.archiveFilms)
            sampleMessage = SampleSourceV2.archiveFilms.message(for: outcome)
            guard outcome != .failed else { return }
            ICloudSettingsSync.shared.pushSoon()
            let sampleId = SampleSeedV2.archiveSourceId
            guard let source = (try? modelContext.fetch(FetchDescriptor<OnDemandSourceV2>(
                predicate: #Predicate { $0.id == sampleId })))?.first
            else { return }
            center.report(
                slug: source.id,
                progress: SourceLoadProgressV2(stage: .loadingChannels))
            do {
                let result = try await ArchiveSourceService(container: container)
                    .refresh(spec: ArchiveSourceSpecV2(source))
                center.finish(slug: source.id)
                if result.resolvedCount > 0 {
                    let dedupe = await DedupeService(container: container).run()
                    FilmDedupeCompletionV2.shared.record(outcome: dedupe)
                }
                sampleMessage = "Internet Archive sample loaded — \(result.resolvedCount) new titles in On Demand."
            } catch {
                center.finish(slug: source.id)
                sampleMessage = "The Archive sample was added, but its titles could not load: \(error.localizedDescription) The On Demand tab will offer the load again."
            }
        }
    }

    private func kindLabel(_ kind: PlaylistKind) -> String {
        switch kind {
        case .live: return "Live TV"
        case .vod: return "Movies / series"
        case .both: return "Both"
        }
    }

    /// One sample row: insert through the shared service,
    /// then load through the runner like an added source
    /// (the empty state's path, reachable once sources
    /// already exist — how Pluto lands on a TV that
    /// already has Free-TV).
    private func loadLiveSample(_ sample: SampleSourceV2) {
        let container = container
        Task {
            let outcome = await SampleSeedService(container: container).loadSample(sample)
            sampleMessage = sample.message(for: outcome)
            guard outcome != .failed, let slug = sample.playlistSlug,
                  let playlist = (try? modelContext.fetch(FetchDescriptor<PlaylistV2>(
                      predicate: #Predicate { $0.slug == slug })))?.first
            else { return }
            ICloudSettingsSync.shared.pushSoon()
            // Not the full-screen loading state: Settings
            // is on screen, and the Guide rebuilds off the
            // load signals when channels land. (The sheet
            // passed its channels @Query's emptiness here;
            // that query is gone, and the spinner question
            // does not need the catalog.)
            runner.startLoad(for: [playlist], guideIsEmpty: false)
        }
    }

    /// Remove a source for good: the cascade deletes its
    /// channels (and any film sources it contributed), the
    /// Keychain secret goes with it, then the row itself —
    /// the iPhone delete's shape, through the same service.
    private func remove(_ playlist: PlaylistV2) {
        let slug = playlist.slug
        Task {
            _ = await SourceAdminService(container: container).purgePlaylist(slug: slug)
            KeychainHelper.deletePlaylistSecret(forSlug: slug)
            modelContext.delete(playlist)
            try? modelContext.save()
            ICloudSettingsSync.shared.pushSoon()
        }
    }
}

// MARK: - Add source

/// The TV's own minimal Add source form — Checkpoint 8's, moved
/// onto the v2 layer at M10: name + URL + type, validated the
/// same way the iPhone validates (M3UValidator, shared), saved
/// as a PlaylistV2 in the TV's own store, and loaded through
/// the Guide's runner. No sign-in here: a playlist that needs a
/// username / password has to be added on the iPhone app for
/// now (each device keeps its own store), and the form says so.
/// M11a moved it here from the Guide unchanged (the
/// Guide's empty state still opens it directly); the
/// full source surface is M11d and sign-in M11e.
struct TVAddSourceView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var runner: GuideLoadRunner

    @State private var name = ""
    @State private var urlText = ""
    @State private var kind: PlaylistKind = .live
    @State private var vpnOnly = false
    @State private var errorText: String?
    @State private var successText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Source") {
                    TextField("Name — e.g. My playlist", text: $name)
                    TextField("Playlist URL — https://…/playlist.m3u", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Type", selection: $kind) {
                        Text("Live TV").tag(PlaylistKind.live)
                        Text("Movies / series").tag(PlaylistKind.vod)
                        Text("Both").tag(PlaylistKind.both)
                    }
                    Toggle("VPN only — only load and play while a VPN is connected", isOn: $vpnOnly)
                }
                Section {
                    Text("Playlists that need a username and password can't be added here yet — sign-in is iPhone / iPad-only for now, and each device keeps its own sources.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
                if let successText {
                    Section { Text(successText).foregroundStyle(.green) }
                }
                Section {
                    Button("Add source") { addSource() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("Add source")
        }
    }

    private func addSource() {
        errorText = nil
        successText = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = urlText.trimmingCharacters(in: .whitespaces)
        // The same validation the iPhone applies: a parseable
        // http(s) URL that really does point at an M3U playlist.
        // The file is fetched and checked here, so a typo'd URL
        // is reported in the form instead of landing as a dead
        // source (the runner would only stamp the row).
        Task {
            do {
                _ = try await M3UValidator.validate(urlString: trimmedURL)
            } catch let error as PlaylistValidationError {
                errorText = error.errorDescription ?? "That playlist could not be loaded."
                return
            } catch {
                errorText = error.localizedDescription
                return
            }
            // A fresh UUID slug, same as the iPhone's Add
            // Playlist: the URL is the identity the user knows,
            // the slug only has to be unique in this store.
            let playlist = PlaylistV2(
                slug: "user-\(UUID().uuidString)",
                name: trimmedName,
                url: trimmedURL,
                kind: kind,
                vpnOnly: vpnOnly
            )
            modelContext.insert(playlist)
            do {
                try modelContext.save()
            } catch {
                errorText = "The source could not be saved: \(error.localizedDescription)"
                return
            }
            ICloudSettingsSync.shared.pushSoon()
            // Load it through the runner (its job outlives
            // this form): a live source's channels appear in
            // the Guide behind this sheet, a VOD source's
            // films in On Demand (M11c) — an explicit add
            // loads immediately, unlike a missing source
            // found at launch.
            runner.startLoad(for: [playlist], guideIsEmpty: false)
            successText = "Added “\(trimmedName)”. It is loading — close this form to watch it land."
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            dismiss()
        }
    }
}

#endif // os(tvOS)
