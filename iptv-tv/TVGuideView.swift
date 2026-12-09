// TVGuideView.swift
//
// The Apple TV Guide — Checkpoint 8 (Apple TV), first slice.
//
// A TV Guide navigable with the Siri Remote only: up / down in
// the channel list, right onto Play, left back, Select to play.
// No taps, no swipes, no long-press, no share sheet. The detail
// pane on the right follows the focused channel; Select on a row
// plays it straight away.
//
// What it shares with the iPhone Guide: the same SwiftData rows
// (GuideChannel / EpgProgramme / UserPlaylist), the same loaders
// (PlaylistLoader / EpgLoader), the same local proxy + AVPlayer
// path (PlayerViewModel), the same profile source toggles, the
// same favourites, the same VPN-only lock. What it does not
// have yet: On Demand, Settings, search, the time-grid, and
// sign-in for a playlist — those stay iPhone / iPad-only for now
// and the UI says so where it matters.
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
// as an ordinary UserPlaylist in the TV's own store and
// fetches it exactly like an added source. The sorted TV
// source UI is M11's; this is the escape hatch ahead of it.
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

struct TVGuideView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \GuideChannel.name) private var channels: [GuideChannel]
    @Query(sort: \EpgProgramme.start) private var programmes: [EpgProgramme]
    @Query private var profiles: [ViewingProfile]
    @Query private var favorites: [Favorite]

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false

    @State private var selectedChannel: GuideChannel?
    @FocusState private var focus: TVGuideFocus?
    /// Key of the channel the detail pane is showing. It follows
    /// the focused row — but it must NOT follow focus onto the
    /// Play button or the header buttons, or the pane would jump
    /// back to the first channel the moment the user moves right
    /// to press Play. It only changes when a channel row itself
    /// gains focus.
    @State private var detailChannelKey: String?
    @State private var showingAddSource = false
    @State private var showingSources = false
    @State private var isEpgLoading = false
    @State private var isRefreshing = false
    /// Appearance gate for the launch load (see
    /// AppearanceLoadGate.swift in the shared sources).
    @State private var loadGate = AppearanceLoadGate()
    @State private var loadError: String?
    @State private var now = Date()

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
                    onLoadSamples: { loadSampleSource() }
                )
            } else if visibleChannels.isEmpty {
                ContentUnavailableView {
                    Label("No channels to show", systemImage: "tv.slash")
                } description: {
                    if let loadError {
                        Text(loadError)
                    } else if favoritesOnly {
                        Text("Favorites only is on and none of the loaded channels is a favorite. Turn it off, or star a channel first.")
                    } else {
                        Text("The sources are added but no channels loaded yet.")
                    }
                } actions: {
                    Button("Refresh") { Task { await refreshAll() } }
                        .buttonStyle(.borderedProminent)
                    Button("Add source") { showingAddSource = true }
                }
            } else {
                guideBody
            }
        }
        .task {
            // Profiles share the playlists; the Default profile must
            // exist before the Guide reads which sources are
            // switched on for it — same as ContentView on iPhone.
            ProfileStore.ensureDefaultProfile(context: modelContext)
            // iCloud settings sync (Key-Value Storage, Apple only,
            // no server). Start after the default profile exists
            // so the first push has a profile to send.
            ICloudSettingsSync.shared.start(context: modelContext)
            // Once per view lifetime, not on every appearance:
            // returning from the player re-runs this .task, and
            // loadMissing used to re-check (and resume) every
            // unfinished source each time. The explicit Refresh
            // button never consults the gate.
            if loadGate.shouldLoad(forKey: "loadMissing") {
                await loadMissing()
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
        .sheet(isPresented: $showingSources) { TVSourcesView() }
        .fullScreenCover(item: $selectedChannel) { channel in
            // The engine picks the player — the same
            // LivePlaybackRouting rule the iPhone applies: a
            // channel whose first origin is a .ts stream plays
            // in the VLC player (TVVLCKit), everything else in
            // the AVPlayer player.
            if LivePlaybackRouting.engine(forOrigins: channel.origins) == .vlc {
                TVVlcPlayerView(channel: channel)
            } else {
                TVPlayerView(channel: channel)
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
            Button("Refresh") { Task { await refreshAll() } }
                .disabled(isRefreshing)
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
                        selectedChannel = channel
                    } label: {
                        TVChannelRow(
                            channel: channel,
                            nowProgramme: currentProgramme(for: channel, now: now),
                            isLocked: isVpnLocked(channel),
                            isFavorite: favoriteKeys.contains(channel.key),
                            isLoadingGuide: epgLoadingSlugs.contains(channel.playlistSlug),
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
                            Text("\(Self.timeFormatter.string(from: current.start)) – \(Self.timeFormatter.string(from: current.end)) · \(current.minutesLeft(from: now)) min left")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            ProgressView(value: current.progress(at: now))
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
                        Text(epgLoadingSlugs.contains(channel.playlistSlug) ? "Guide data is loading…" : "No guide data for this channel.")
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
                        Button("Play") { selectedChannel = channel }
                            .buttonStyle(.borderedProminent)
                            .focused($focus, equals: .play)
                            .disabled(isVpnLocked(channel) || channel.origins.isEmpty)
                        Button(favoriteKeys.contains(channel.key) ? "Remove favorite" : "Add favorite") {
                            toggleFavorite(channel)
                        }
                    }
                    if channel.origins.isEmpty {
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

    private var livePlaylists: [UserPlaylist] {
        // Profiles share the playlists: a profile only decides
        // which of them are switched on for it — same as the
        // iPhone Guide.
        let profile = ProfileStore.activeProfile(profiles: profiles)
        return playlists.filter { ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive }
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map(\.key))
    }

    private var liveChannels: [GuideChannel] {
        let slugs = Set(livePlaylists.map(\.slug))
        return channels.filter { slugs.contains($0.playlistSlug) }
    }

    private var visibleChannels: [GuideChannel] {
        liveChannels.filter { channel in
            if !adultVisible, channel.categories.contains("Adult") { return false }
            if favoritesOnly, !favoriteKeys.contains(channel.key) { return false }
            if channel.origins.isEmpty { return false }
            return true
        }
    }

    private var programmesByChannel: [String: [EpgProgramme]] {
        Dictionary(grouping: programmes, by: \.channelId)
    }

    private func programmes(for channel: GuideChannel) -> [EpgProgramme] {
        programmesByChannel[EpgParser.normalizeChannelId(channel.tvgId)] ?? []
    }

    private func currentProgramme(for channel: GuideChannel, now: Date) -> EpgProgramme? {
        programmes(for: channel).first { $0.start <= now && now < $0.end }
    }

    private func nextProgramme(for channel: GuideChannel, now: Date) -> EpgProgramme? {
        programmes(for: channel).first { $0.start >= now }
    }

    /// True when this channel's playlist is VPN-only and no VPN
    /// is detected right now. On tvOS the stub VpnMonitor never
    /// detects one (see VpnMonitor.swift), so VPN-only sources
    /// stay locked on TV — the row and the Play button say so
    /// instead of failing silently in the player.
    private func isVpnLocked(_ channel: GuideChannel) -> Bool {
        guard let playlist = playlists.first(where: { $0.slug == channel.playlistSlug }) else { return false }
        return playlist.vpnOnly && !VpnMonitor.shared.isVpnDetected
    }

    /// Slugs of the playlists whose guide is still downloading, so
    /// a row can say "Loading…" instead of "Unknown".
    private var epgLoadingSlugs: Set<String> {
        guard isEpgLoading else { return [] }
        return Set(livePlaylists.filter {
            !$0.epgURL.isEmpty && $0.epgLastFetchedAt == nil && $0.epgLastFetchError == nil
        }.map(\.slug))
    }

    private var detailChannel: GuideChannel? {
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

    private func toggleFavorite(_ channel: GuideChannel) {
        if let existing = favorites.first(where: { $0.key == channel.key }) {
            modelContext.delete(existing)
        } else {
            modelContext.insert(Favorite(
                key: channel.key,
                name: channel.name,
                tvgId: channel.tvgId,
                streamURL: channel.streamURL
            ))
        }
        try? modelContext.save()
    }

    // MARK: - Loading

    /// Fetch any enabled live playlist that has no stored channels
    /// yet, and the guides of playlists that have never loaded one
    /// — same as the iPhone Guide on open.
    private func loadMissing() async {
        let missing = livePlaylists.filter { playlist in
            !channels.contains { $0.playlistSlug == playlist.slug }
                && playlist.lastFetchedAt == nil
        }
        if !missing.isEmpty {
            for playlist in missing {
                do {
                    _ = try await PlaylistLoader.refresh(playlist, context: modelContext)
                } catch {
                    playlist.lastFetchError = error.localizedDescription
                    loadError = error.localizedDescription
                    try? modelContext.save()
                }
            }
        }
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshMissing(livePlaylists, context: modelContext)
    }

    private func refreshAll() async {
        isRefreshing = true
        loadError = nil
        defer { isRefreshing = false }
        await PlaylistLoader.refreshAll(livePlaylists, context: modelContext)
        if let failed = livePlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshAll(livePlaylists, context: modelContext, force: true)
    }

    /// The empty state's "Load sample sources" button: insert
    /// the Free-TV sample as an ordinary playlist in the TV's
    /// own store, then fetch its channels and guide exactly
    /// like the Add source form does after validation — no
    /// typing a URL with the remote. Live sample only: the
    /// iPhone seed's Archive half is On Demand, which the TV
    /// does not have yet (M11).
    ///
    /// Idempotent: the sample is looked up by its slug (the
    /// model's unique attribute) before anything is inserted.
    /// Check + insert + save are synchronous, with no await
    /// between them, so a second tap can only ever find the
    /// row already there — and then it just refreshes it.
    /// The empty state transitions on its own once the row
    /// exists and its channels land.
    private func loadSampleSource() {
        let sampleSlug = TVSampleSource.slug
        let descriptor = FetchDescriptor<UserPlaylist>(
            predicate: #Predicate { $0.slug == sampleSlug })
        let existing = (try? modelContext.fetch(descriptor))?.first
        if let existing {
            Task {
                _ = try? await PlaylistLoader.refresh(existing, context: modelContext)
                _ = try? await EpgLoader.refresh(existing, context: modelContext)
            }
            return
        }
        let playlist = UserPlaylist(
            slug: TVSampleSource.slug,
            name: TVSampleSource.name,
            url: TVSampleSource.url,
            kind: .live
        )
        modelContext.insert(playlist)
        do {
            try modelContext.save()
        } catch {
            // A failed save leaves the empty state in place;
            // the button stays there to try again.
            return
        }
        ICloudSettingsSync.shared.pushSoon()
        Task {
            do {
                _ = try await PlaylistLoader.refresh(playlist, context: modelContext)
                _ = try await EpgLoader.refresh(playlist, context: modelContext)
            } catch {
                playlist.lastFetchError = error.localizedDescription
                try? modelContext.save()
            }
        }
    }
}

// MARK: - Channel row

/// One channel row: logo, name, what's on now with progress, and
/// the lock / favorite marks. The focused row is the only one
/// that looks raised — the focus engine, not a tap, is how the
/// user moves here.
private struct TVChannelRow: View {
    let channel: GuideChannel
    let nowProgramme: EpgProgramme?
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
                    ProgressView(value: current.progress(at: now))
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

/// The one sample the TV loads: the Free-TV project's
/// playlist (free-to-air channels) — the same live sample
/// the iPhone app seeds (SampleSeedV2 on the v2 side), with
/// the same slug and name, but written as a v1 UserPlaylist
/// because the TV keeps its own store on the v1 models
/// until M10 / M11.
private enum TVSampleSource {
    static let slug = "sample-freetv"
    static let name = "Sample — Free-TV (free-to-air)"
    static let url =
        "https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8"
}

private struct TVEmptySourcesView: View {
    let onAddSource: () -> Void
    let onLoadSamples: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No sources yet", systemImage: "tv.slash")
        } description: {
            // Honest about the store: the TV keeps its own
            // playlists — the iPhone's do not sync to it — so
            // "add one on your iPhone" would be a lie here.
            Text("Apple TV ships empty, like the iPhone app — no playlists are bundled. Add your own source below, or load the free sample playlist to get started.")
        } actions: {
            Button("Add source", action: onAddSource)
                .buttonStyle(.borderedProminent)
            Button("Load sample sources", action: onLoadSamples)
        }
    }
}

// MARK: - Add source

/// Minimal add-source form for TV: name + URL + type. No sign-in
/// in this slice — a playlist that needs a username and password
/// can't be added here yet; the form says so, instead of taking
/// credentials it cannot use. The URL is validated (fetched and
/// parsed) before anything is stored, same as the iPhone's Add
/// Playlist, and the new playlist's channels and guide are
/// fetched right away so the Guide shows them without waiting
/// for the next launch.
private struct TVAddSourceView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var urlString = ""
    @State private var kind: PlaylistKind = .live
    @State private var vpnOnly = false
    @State private var isValidating = false
    @State private var errorMessage: String?
    @State private var successMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Playlist URL (.m3u or .m3u8)", text: $urlString)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Picker("Type", selection: $kind) {
                    ForEach(PlaylistKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                if kind == .both {
                    Text("Live + On Demand: direct video files in this playlist become films; HLS streams and other entries become channels. .m3u8 entries are always channels.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("VPN") {
                    Toggle("Only when VPN is connected", isOn: $vpnOnly)
                    Text("When on, this source is shown locked and cannot play unless a VPN is detected. Apple TV cannot detect a VPN, so a VPN-only source added here stays locked on TV.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Sign-in is iPhone / iPad-only for now — a playlist that needs a username and password can't be added here yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if let successMessage {
                    Text(successMessage).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Add source")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { addSource() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || urlString.trimmingCharacters(in: .whitespaces).isEmpty
                                  || isValidating)
                }
            }
        }
    }

    private func addSource() {
        isValidating = true
        errorMessage = nil
        successMessage = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let entries = try await M3UValidator.validate(urlString: trimmedURL)
                let playlist = UserPlaylist(
                    slug: "user-\(UUID().uuidString)",
                    name: trimmedName,
                    url: trimmedURL,
                    kind: kind,
                    vpnOnly: vpnOnly
                )
                modelContext.insert(playlist)
                try modelContext.save()
                ICloudSettingsSync.shared.pushSoon()
                do {
                    _ = try await PlaylistLoader.refresh(playlist, context: modelContext)
                    _ = try await EpgLoader.refresh(playlist, context: modelContext)
                } catch {
                    playlist.lastFetchError = error.localizedDescription
                    try? modelContext.save()
                }
                isValidating = false
                successMessage = "Added “\(trimmedName)” — \(entries) entries."
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            } catch {
                isValidating = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Sources list

/// The sources on this Apple TV, with a way to remove one again.
/// Adding without removing would be a trap — a mistyped URL
/// would sit in the Guide forever — so this list is part of the
/// first slice even though full Settings is not.
private struct TVSourcesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @State private var pendingDelete: UserPlaylist?

    var body: some View {
        NavigationStack {
            List {
                if playlists.isEmpty {
                    Text("No sources yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name)
                                .font(.title3)
                            Text("\(playlist.kind.label)\(playlist.vpnOnly ? " · VPN only" : "")")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") { pendingDelete = playlist }
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    Text("Sources live on this Apple TV only — they are not shared with the iPhone app, and On Demand sources are managed on iPhone / iPad for now.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Sources")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Remove this source?", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ), presenting: pendingDelete) { playlist in
                Button("Remove", role: .destructive) {
                    remove(playlist)
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { playlist in
                Text("“\(playlist.name)” and its loaded channels will be removed from this Apple TV.")
            }
        }
    }

    private func remove(_ playlist: UserPlaylist) {
        PlaylistLoader.deleteChannels(for: playlist.slug, context: modelContext)
        PlaylistLoader.deleteFilms(for: playlist.slug, context: modelContext)
        KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
        modelContext.delete(playlist)
        try? modelContext.save()
        ICloudSettingsSync.shared.pushSoon()
    }
}
#endif // os(tvOS)
