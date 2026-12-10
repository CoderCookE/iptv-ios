// TVGuideView.swift
//
// The Apple TV Guide — Checkpoint 8 (Apple TV), first slice;
// moved onto the v2 layer at M10 (docs/REBUILD.md B.7).
//
// A TV Guide navigable with the Siri Remote only: up / down in
// the channel list, right onto Play, left back, Select to play.
// No taps, no swipes, no long-press, no share sheet. The detail
// pane on the right follows the focused channel; Select on a row
// plays it straight away.
//
// What it shares with the iPhone Guide: the same SwiftData rows
// (ChannelV2 / ProgrammeV2 / PlaylistV2), the same load path
// (GuideLoadRunner over IngestService + EpgIngestService), the
// same local proxy + player models (LivePlayerModelV2 /
// VlcLivePlayerModelV2, fed play data resolved by
// PlaybackService), the same profile source toggles, the same
// favourites, the same VPN-only lock. What it does not have
// yet: On Demand, Settings, search, the time-grid, and
// sign-in for a playlist — those stay iPhone / iPad-only for
// now and the UI says so where it matters (the sorted TV UI
// is M11's).
//
// Adding a source: Apple TV ships empty, like the iPhone app —
// no playlists are bundled. But the TV keeps its own store (the
// iPhone's playlists do not sync to it), so the Guide has a
// minimal Add source form of its own (name + URL + type; no
// sign-in yet) and a Sources list to remove one again. Without
// that, the first TV build could never show a channel at all.
//
// Demo stopgap (Dec 9, 2026): the empty state also offers a
// "Load sample sources" button — the same Free-TV sample the
// iPhone app seeds — because typing a playlist URL with the
// Siri Remote (and no paste in the TV simulator) leaves the
// TV stuck on this empty state. One tap inserts the sample
// as an ordinary PlaylistV2 in the TV's own store and loads
// it through the runner exactly like an added source. The
// sorted TV source UI is M11's; this is the escape hatch
// ahead of it. Dec 10, 2026: the button became the live
// sample LIST (Free-TV / Pluto, one focusable button each,
// shared SampleSeedService rows), and Sources carries the
// same rows so a later sample is reachable once sources
// already exist.
//
// Not compiled here (no Xcode); Swift verified by inspection only.

#if os(tvOS)
import SwiftUI
import SwiftData

/// Which element the Siri Remote is focused on. The focus engine
/// moves between them spatially (up / down in the channel list,
/// right onto Play, left back); this only tracks it so the detail
/// pane follows the focused channel.
private enum TVGuideFocus: Hashable {
    case channel(String)
    case play
    case addSource
    case sources
    case favorites
    case refresh
}

/// A channel chosen for playback, with its play data already
/// resolved: the full-screen cover's item, so the player views
/// receive values and never touch the store.
private struct TVPlaySelection: Identifiable {
    let data: ChannelPlayDataV2
    var id: String { data.channelKey }
}

struct TVGuideView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \ChannelV2.name) private var channels: [ChannelV2]
    @Query(sort: \ProgrammeV2.start) private var programmes: [ProgrammeV2]
    @Query private var profiles: [ViewingProfileV2]
    @Query private var favorites: [FavoriteV2]

    /// The Guide's load runner (TVApp owns it): missing
    /// loads, refresh, and the guide phase all run through
    /// it, and its published state drives this view's
    /// loading and error lines.
    @EnvironmentObject private var runner: GuideLoadRunner

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false

    /// The TV store, handed down by TVApp: the services
    /// (setup copy, playback, source admin) are built on
    /// it, never on the view's context.
    let container: ModelContainer
    private let playbackService: PlaybackService

    @FocusState private var focus: TVGuideFocus?
    /// Key of the channel the detail pane is showing. It follows
    /// the focused row — but it must NOT follow focus onto the
    /// Play button or the header buttons, or the pane would jump
    /// back to the first channel the moment the user moves right
    /// to press Play. It only changes when a channel row itself
    /// gains focus.
    @State private var detailChannelKey: String?
    @State private var playSelection: TVPlaySelection?
    @State private var showingAddSource = false
    @State private var showingSources = false
    /// Appearance gate for the launch load (see
    /// AppearanceLoadGate.swift in the shared sources).
    @State private var loadGate = AppearanceLoadGate()
    @State private var now = Date()

    init(container: ModelContainer) {
        self.container = container
        self.playbackService = PlaybackService(container: container)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    var body: some View {
        Group {
            if livePlaylists.isEmpty {
                TVEmptySourcesView(
                    onAddSource: { showingAddSource = true },
                    onLoadSample: { loadLiveSample($0) }
                )
            } else if visibleChannels.isEmpty {
                ContentUnavailableView {
                    Label("No channels to show", systemImage: "tv.slash")
                } description: {
                    if let loadError = runner.loadError {
                        Text(loadError)
                    } else if favoritesOnly {
                        Text("Favorites only is on and none of the loaded channels is a favorite. Turn it off, or star a channel first.")
                    } else {
                        Text("The sources are added but no channels loaded yet.")
                    }
                } actions: {
                    Button("Refresh") { refreshAll() }
                        .buttonStyle(.borderedProminent)
                    Button("Add source") { showingAddSource = true }
                }
            } else {
                guideBody
            }
        }
        .task {
            // The one-time setup copy first (B.6, M10): the
            // TV's own v1-era playlists / profiles / provider
            // prefs carry into its v2 store before anything
            // reads them — the service reads this sandbox's
            // legacy store file, and its done marker makes
            // every later launch a no-op.
            _ = await SetupCopyService(container: container).copyIfNeeded()
            // Profiles share the playlists; the Default profile must
            // exist before the Guide reads which sources are
            // switched on for it — same as ContentView on iPhone.
            ProfileStoreV2.ensureDefaultProfile(context: modelContext)
            // iCloud settings sync (Key-Value Storage, Apple only,
            // no server). Start after the default profile exists
            // so the first push has a profile to send — on the
            // v2 container, as of the M10 sync port.
            ICloudSettingsSync.shared.start(context: ModelContext(container))
            // Once per view lifetime, not on every appearance:
            // returning from the player re-runs this .task, and
            // the missing load used to re-check (and resume) every
            // unfinished source each time. The explicit Refresh
            // button never consults the gate. The runner itself
            // decides what is missing (never-fetched playlists,
            // never-loaded guides); the targets are simply the
            // enabled live sources.
            if loadGate.shouldLoad(forKey: "loadMissing") {
                runner.startLoad(for: livePlaylists, guideIsEmpty: programmes.isEmpty)
                if !Task.isCancelled { loadGate.markLoaded("loadMissing") }
            }
            ensureFocus()
        }
        .task {
            // Re-render now / next about once a minute. A 60-second
            // tick is all the progress bars and minutes-left need.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                now = Date()
            }
        }
        .onChange(of: channels.count) { _, _ in ensureFocus() }
        .onChange(of: focus) { _, newFocus in
            if case .channel(let key) = newFocus {
                detailChannelKey = key
            }
        }
        .sheet(isPresented: $showingAddSource) { TVAddSourceView() }
        .sheet(isPresented: $showingSources) { TVSourcesView(container: container) }
        .fullScreenCover(item: $playSelection) { selection in
            // The engine picks the player — the same
            // LivePlaybackRouting rule the iPhone applies: a
            // channel whose first origin is a .ts stream plays
            // in the VLC player (TVVLCKit), everything else in
            // the AVPlayer player.
            if LivePlaybackRouting.engine(forOrigins: selection.data.origins) == .vlc {
                TVVlcPlayerView(data: selection.data)
            } else {
                TVPlayerView(data: selection.data)
            }
        }
    }

    // MARK: - Layout

    private var guideBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            HStack(alignment: .top, spacing: 48) {
                channelList
                    .frame(width: 560)
                detailPane
            }
            .padding(.horizontal, 48)
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 24) {
            Text("Guide")
                .font(.largeTitle)
                .bold()
            Text("\(visibleChannels.count) channels · \(livePlaylists.count) sources")
                .font(.title3)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                favoritesOnly.toggle()
            } label: {
                Label(favoritesOnly ? "Favorites only: On" : "Favorites only: Off",
                      systemImage: favoritesOnly ? "star.fill" : "star")
            }
            .focused($focus, equals: .favorites)
            Button("Sources") { showingSources = true }
                .focused($focus, equals: .sources)
            Button("Add source") { showingAddSource = true }
                .focused($focus, equals: .addSource)
            Button("Refresh") { refreshAll() }
                .disabled(runner.isLoading || runner.isLoadingMissing)
                .focused($focus, equals: .refresh)
        }
        .padding(.horizontal, 48)
        .padding(.vertical, 16)
    }

    private var footer: some View {
        Text("On Demand, Settings, and playlist sign-in are iPhone / iPad-only for now.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 48)
            .padding(.vertical, 12)
    }

    private var channelList: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(visibleChannels) { channel in
                    Button {
                        selectForPlay(channel)
                    } label: {
                        TVChannelRow(
                            channel: channel,
                            nowProgramme: currentProgramme(for: channel, now: now),
                            isLocked: isVpnLocked(channel),
                            isFavorite: favoriteKeys.contains(channel.key),
                            isLoadingGuide: isLoadingGuide(channel),
                            now: now
                        )
                    }
                    .buttonStyle(TVChannelRowButtonStyle())
                    .focused($focus, equals: .channel(channel.key))
                }
            }
            .padding(.vertical, 8)
        }
    }

    /// The detail pane follows the last focused channel, falling
    /// back to the first channel when nothing has been focused
    /// yet (focus on a header button must not move the pane).
    private var detailPane: some View {
        Group {
            if let channel = detailChannel ?? visibleChannels.first {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 20) {
                        CachedPosterImage(
                            urlString: channel.logoURL,
                            width: 160, height: 120,
                            placeholderSystemImage: "tv"
                        )
                        VStack(alignment: .leading, spacing: 6) {
                            Text(channel.name)
                                .font(.largeTitle)
                                .bold()
                                .lineLimit(2)
                            if let playlist = playlists.first(where: { $0.slug == channel.playlistSlug }) {
                                Text(playlist.name)
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                            }
                            if favoriteKeys.contains(channel.key) {
                                Label("Favorite", systemImage: "star.fill")
                                    .font(.callout)
                                    .foregroundStyle(.yellow)
                            }
                        }
                    }
                    if isVpnLocked(channel) {
                        Label(VpnMonitor.vpnRestrictedMessage, systemImage: "lock.fill")
                            .font(.title3)
                            .foregroundStyle(.red)
                    }
                    if let current = currentProgramme(for: channel, now: now) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Now")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Text(current.title)
                                .font(.title2)
                                .bold()
                            Text("\(Self.timeFormatter.string(from: current.start)) – \(Self.timeFormatter.string(from: current.end)) · \(programmeMinutesLeft(current, from: now)) min left")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            ProgressView(value: programmeProgress(current, at: now))
                                .tint(.white)
                            if !current.desc.isEmpty {
                                Text(current.desc)
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                            }
                        }
                    } else if channel.hasGuideData {
                        Text("Nothing listed right now.")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(isLoadingGuide(channel) ? "Guide data is loading…" : "No guide data for this channel.")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    if let next = nextProgramme(for: channel, now: now) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Next")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            Text("\(next.title) · \(Self.timeFormatter.string(from: next.start))")
                                .font(.title3)
                        }
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 20) {
                        Button("Play") { selectForPlay(channel) }
                            .buttonStyle(.borderedProminent)
                            .focused($focus, equals: .play)
                            .disabled(isVpnLocked(channel) || channel.primaryStreamURL.isEmpty)
                        Button(favoriteKeys.contains(channel.key) ? "Remove favorite" : "Add favorite") {
                            toggleFavorite(channel)
                        }
                    }
                    if channel.primaryStreamURL.isEmpty {
                        Text("This channel has no stream address saved.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Select a channel to see what's on.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Data

    private var livePlaylists: [PlaylistV2] {
        // Profiles share the playlists: a profile only decides
        // which of them are switched on for it — same as the
        // iPhone Guide.
        let profile = ProfileStoreV2.activeProfile(profiles: profiles)
        return playlists.filter { ProfileStoreV2.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive }
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map(\.key))
    }

    private var liveChannels: [ChannelV2] {
        let slugs = Set(livePlaylists.map(\.slug))
        return channels.filter { slugs.contains($0.playlistSlug) }
    }

    private var visibleChannels: [ChannelV2] {
        liveChannels.filter { channel in
            if !adultVisible, channel.categoryKeys.contains(";Adult;") { return false }
            if favoritesOnly, !favoriteKeys.contains(channel.key) { return false }
            if channel.primaryStreamURL.isEmpty { return false }
            return true
        }
    }

    private var programmesByChannel: [String: [ProgrammeV2]] {
        Dictionary(grouping: programmes, by: \.channelId)
    }

    private func programmes(for channel: ChannelV2) -> [ProgrammeV2] {
        // ProgrammeV2.channelId is stored normalised, in the
        // same spelling as the channel's tvgKey — the join
        // needs no further normalisation (M8's unification).
        programmesByChannel[channel.tvgKey] ?? []
    }

    private func currentProgramme(for channel: ChannelV2, now: Date) -> ProgrammeV2? {
        programmes(for: channel).first { $0.start <= now && now < $0.end }
    }

    private func nextProgramme(for channel: ChannelV2, now: Date) -> ProgrammeV2? {
        programmes(for: channel).first { $0.start >= now }
    }

    /// v1's EpgProgramme helpers, over v2 values (the v2
    /// programme row is a plain record; the two formulas are
    /// v1's, unchanged).
    private func programmeMinutesLeft(_ programme: ProgrammeV2, from now: Date) -> Int {
        max(0, Int(ceil(programme.end.timeIntervalSince(now) / 60)))
    }

    private func programmeProgress(_ programme: ProgrammeV2, at now: Date) -> Double {
        let total = programme.end.timeIntervalSince(programme.start)
        guard total > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(programme.start) / total))
    }

    /// True when this channel's playlist is VPN-only and no VPN
    /// is detected right now. On tvOS the stub VpnMonitor never
    /// detects one (see VpnMonitor.swift), so VPN-only sources
    /// stay locked on TV — the row and the Play button say so
    /// instead of failing silently in the player.
    private func isVpnLocked(_ channel: ChannelV2) -> Bool {
        guard let playlist = playlists.first(where: { $0.slug == channel.playlistSlug }) else { return false }
        return playlist.vpnOnly && !VpnMonitor.shared.isVpnDetected
    }

    /// True while a load flow that includes the guide phase
    /// is running and this channel has no guide coverage
    /// marked yet, so a row can say "Loading…" instead of
    /// "Unknown". (v1 tracked this per playlist from its
    /// stamps; the runner's flows are the v2 source of the
    /// state, and M11 can refine it per source.)
    private func isLoadingGuide(_ channel: ChannelV2) -> Bool {
        (runner.isLoading || runner.isLoadingMissing) && !channel.hasGuideData
    }

    private var detailChannel: ChannelV2? {
        guard let key = detailChannelKey else { return nil }
        return visibleChannels.first { $0.key == key }
    }

    /// Put focus on the first channel when nothing has it yet
    /// (first launch, or the list filling in after a load).
    private func ensureFocus() {
        guard focus == nil, let first = visibleChannels.first else { return }
        focus = .channel(first.key)
        detailChannelKey = first.key
    }

    private func toggleFavorite(_ channel: ChannelV2) {
        if let existing = favorites.first(where: { $0.key == channel.key }) {
            modelContext.delete(existing)
        } else {
            modelContext.insert(FavoriteV2(
                key: channel.key,
                name: channel.name,
                tvgId: channel.tvgId,
                streamURL: channel.primaryStreamURL
            ))
        }
        try? modelContext.save()
    }

    // MARK: - Playback

    /// Resolve the channel's play data (one indexed origins
    /// fetch in the PlaybackService, auth resolved at play
    /// time) and present the player the routing rule picks.
    private func selectForPlay(_ channel: ChannelV2) {
        let key = channel.key
        Task {
            let data = await playbackService.channelPlayData(channelKey: key)
            playSelection = TVPlaySelection(data: data)
        }
    }

    // MARK: - Loading

    /// The Refresh button: a full refresh of every enabled
    /// live source through the runner (channels + forced
    /// guide phase), as v1's Refresh did through the loaders.
    private func refreshAll() {
        runner.refreshAll(targets: livePlaylists)
    }

    /// One live sample row's button (the empty state and,
    /// in its own copy, Sources): insert that sample
    /// through the shared SampleSeedService — same slugs
    /// and rows as the iPhone, Free-TV or Pluto — then
    /// load it through the runner exactly like an added
    /// source, no typing a URL with the remote. Live
    /// samples only: the Archive sample is On Demand,
    /// which the TV does not have yet (M11). Idempotent
    /// in the service; an already-present sample just
    /// loads again.
    private func loadLiveSample(_ sample: SampleSourceV2) {
        let container = container
        Task {
            _ = await SampleSeedService(container: container).loadSample(sample)
            guard let slug = sample.playlistSlug,
                  let playlist = (try? modelContext.fetch(FetchDescriptor<PlaylistV2>(
                      predicate: #Predicate { $0.slug == slug })))?.first
            else { return }
            ICloudSettingsSync.shared.pushSoon()
            runner.startLoad(for: [playlist], guideIsEmpty: programmes.isEmpty)
        }
    }
}

// MARK: - Channel row

/// One channel row: logo, name, what's on now with progress, and
/// the lock / favorite marks. The focused row is the only one
/// that looks raised — the focus engine, not a tap, is how the
/// user moves here.
private struct TVChannelRow: View {
    let channel: ChannelV2
    let nowProgramme: ProgrammeV2?
    let isLocked: Bool
    let isFavorite: Bool
    let isLoadingGuide: Bool
    let now: Date

    var body: some View {
        HStack(spacing: 16) {
            CachedPosterImage(
                urlString: channel.logoURL,
                width: 72, height: 54,
                placeholderSystemImage: "tv"
            )
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(channel.name)
                        .font(.title3)
                        .bold()
                        .lineLimit(1)
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .foregroundStyle(.yellow)
                    }
                    if isLocked {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.red)
                    }
                }
                if let current = nowProgramme {
                    Text(current.title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    ProgressView(value: progress(of: current, at: now))
                        .tint(.white)
                } else if channel.hasGuideData {
                    Text("Nothing listed right now")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(isLoadingGuide ? "Loading…" : "Unknown")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    /// v1's EpgProgramme.progress formula, over the v2 value.
    private func progress(of programme: ProgrammeV2, at now: Date) -> Double {
        let total = programme.end.timeIntervalSince(programme.start)
        guard total > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(programme.start) / total))
    }
}

/// Focused rows lift and tint; unfocused rows stay flat. The
/// focus ring itself is the system's — this only makes the
/// focused row unmistakable at TV distance.
///
/// The chrome lives in a wrapper view rather than directly
/// in the style: `ButtonStyleConfiguration` has no focus
/// member (only `label` and `isPressed` — reading
/// `configuration.isFocused` was a compile error). On tvOS
/// the focus state reaches a button's content through the
/// `\.isFocused` environment value, which only a `View` can
/// read, so the style hands its label to `TVChannelRowBody`
/// and the body reads the environment.
private struct TVChannelRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVChannelRowBody(label: configuration.label)
    }
}

private struct TVChannelRowBody<Label: View>: View {
    @Environment(\.isFocused) private var isFocused
    let label: Label

    var body: some View {
        label
            .background(isFocused ? Color.accentColor.opacity(0.3) : Color.secondary.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .scaleEffect(isFocused ? 1.02 : 1.0)
    }
}

// MARK: - Empty state

/// The TV empty state: add a source, or load one of the
/// live samples by name (the sample list, TV-shaped —
/// big focusable buttons, one sample each; Sources
/// carries the same rows once sources exist).
private struct TVEmptySourcesView: View {
    let onAddSource: () -> Void
    let onLoadSample: (SampleSourceV2) -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No sources yet", systemImage: "tv.slash")
        } description: {
            // Honest about the store: the TV keeps its own
            // playlists — the iPhone's do not sync to it — so
            // "add one on your iPhone" would be a lie here.
            Text("Apple TV ships empty, like the iPhone app — no playlists are bundled. Add your own source below, or load a free sample playlist to get started.")
        } actions: {
            VStack(spacing: 16) {
                Button("Add source", action: onAddSource)
                    .buttonStyle(.borderedProminent)
                ForEach(SampleSourceV2.liveSamples, id: \.self) { sample in
                    Button("Load \(sample.label) sample") { onLoadSample(sample) }
                }
            }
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
/// The sorted TV source UI is M11's.
private struct TVAddSourceView: View {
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
            // the Guide behind this sheet; a VOD-only source
            // loads its films into the store (On Demand
            // itself is iPhone / iPad-only for now — M11).
            runner.startLoad(for: [playlist], guideIsEmpty: false)
            successText = "Added “\(trimmedName)”. Its channels are loading — close this form to watch them land in the Guide."
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            dismiss()
        }
    }
}

// MARK: - Sources

/// The TV's sources list — Checkpoint 8's, moved onto the v2
/// layer at M10: every playlist in the TV's own store with its
/// kind, channel count (from the store's own rows), load state,
/// and a Remove action. Removal is the M6 cascade
/// (SourceAdminService.purgePlaylist — channels and film
/// sources go with the row) plus the Keychain secret, the same
/// shape as the iPhone's source delete. The sorted TV source
/// UI is M11's.
private struct TVSourcesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var runner: GuideLoadRunner
    @State private var sampleMessage: String?
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query private var channels: [ChannelV2]

    /// The TV store, for the delete cascade's service.
    let container: ModelContainer

    var body: some View {
        NavigationStack {
            List {
                if playlists.isEmpty {
                    Text("No sources added yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name)
                                .font(.title3)
                                .bold()
                            Text("\(kindLabel(playlist.kind)) · \(channelCount(for: playlist)) channels\(playlist.vpnOnly ? " · VPN only" : "")")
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
                Section("Sample sources") {
                    ForEach(SampleSourceV2.liveSamples, id: \.self) { sample in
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
                            if let slug = sample.playlistSlug,
                               playlists.contains(where: { $0.slug == slug }) {
                                Text("Loaded")
                                    .foregroundStyle(.secondary)
                            } else {
                                Button("Load") { loadLiveSample(sample) }
                            }
                        }
                        .padding(.vertical, 8)
                    }
                    if let sampleMessage {
                        Text(sampleMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Sources")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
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

    private func channelCount(for playlist: PlaylistV2) -> Int {
        channels.count { $0.playlistSlug == playlist.slug }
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
            runner.startLoad(for: [playlist], guideIsEmpty: channels.isEmpty)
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
#endif // os(tvOS)
