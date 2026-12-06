// GuideView.swift
//
// The Guide — the one place to watch, as in the web app.
// Checkpoint 3: tapping a channel opens its details, and Play opens
// the native player, which streams through the local proxy on the
// device (header-gated channels, origin fall-through, AirPlay).
// Checkpoint 6: each playlist's XMLTV guide is loaded into
// SwiftData, and a channel's programme slot shows the programme
// playing now — title, progress bar, minutes left — or the next
// programme, "Loading…" while its guide is still downloading, or
// "Unknown" when its playlist declares no guide. Nothing is faked:
// a channel with no programme data says so, and "Only guide data"
// hides exactly those channels.

import SwiftUI
import SwiftData

struct GuideView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \GuideChannel.name) private var channels: [GuideChannel]
    @Query(sort: \Favorite.createdAt) private var favorites: [Favorite]
    @Query(sort: \EpgProgramme.start) private var programmes: [EpgProgramme]

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false

    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var isEpgLoading: Bool = false
    @State private var loadError: String?
    @State private var selectedChannel: GuideChannel?
    /// Row id shared by the pinned channel column and the programme
    /// grid, so the two vertical scroll views stay in step.
    @State private var rowScrollID: String?
    /// Hour id in the time ruler; "hour-1" is the hour containing now.
    @State private var hourScrollID: String? = "hour-1"

    private let rowHeight: CGFloat = 56
    private let rulerHeight: CGFloat = 30
    private let channelColumnWidth: CGFloat = 132
    private let hourWidth: CGFloat = 120
    private let hoursShown = 12

    private var livePlaylists: [UserPlaylist] {
        playlists.filter { $0.isEnabled && $0.kind == .live }
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map(\.key))
    }

    private var visibleChannels: [GuideChannel] {
        let slugs = Set(livePlaylists.map(\.slug))
        return channels.filter { channel in
            guard slugs.contains(channel.playlistSlug) else { return false }
            if !adultVisible, channel.categories.contains("Adult") { return false }
            if favoritesOnly, !favoriteKeys.contains(channel.key) { return false }
            if onlyGuideData, !channel.hasGuideData { return false }
            if !searchText.isEmpty,
               !channel.name.localizedCaseInsensitiveContains(searchText) { return false }
            return true
        }
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 60)) { timeline in
            let now = timeline.date
            NavigationStack {
                VStack(spacing: 0) {
                    if livePlaylists.isEmpty {
                        ContentUnavailableView {
                            Label("No playlists yet", systemImage: "tv")
                        } description: {
                            Text("This app ships with no channels. Add a playlist in Settings to see its channels here.")
                        } actions: {
                            Text("Open the Settings tab to add one.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if isLoading, visibleChannels.isEmpty, loadError == nil {
                        ProgressView("Loading channels…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if visibleChannels.isEmpty {
                        ContentUnavailableView {
                            Label("No channels to show", systemImage: "tv.slash")
                        } description: {
                            Text(emptyReason)
                        } actions: {
                            if loadError != nil {
                                Button("Try again") { Task { await refreshAll() } }
                            }
                        }
                    } else {
                        guideGrid(now: now)
                    }
                }
                .navigationTitle("Guide")
                .searchable(text: $searchText, prompt: "Search channels")
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Menu {
                            Toggle("Favorites only", isOn: $favoritesOnly)
                            Toggle("Only guide data", isOn: $onlyGuideData)
                        } label: {
                            Label("Guide options", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Now") { hourScrollID = "hour-1" }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            Task { await refreshAll() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(isLoading)
                    }
                }
                .task {
                    await loadMissingChannels()
                    await loadMissingEpg()
                }
                .onChange(of: livePlaylists.map(\.slug)) { _, _ in
                    Task {
                        await loadMissingChannels()
                        await loadMissingEpg()
                    }
                }
                .sheet(item: $selectedChannel) { channel in
                    ChannelDetailView(
                        channel: channel,
                        isFavorite: favoriteKeys.contains(channel.key),
                        nowPlaying: currentProgramme(for: channel, now: Date())
                    ) {
                        toggleFavorite(channel)
                    }
                }
            }
        }
    }

    private var emptyReason: String {
        if let loadError {
            return loadError
        }
        if onlyGuideData {
            return "Only guide data is on, and no channels have programme data yet. Add a playlist that declares a guide, or pull to refresh — channels without guide data are hidden while this is on."
        }
        if favoritesOnly {
            return "No favorite channels match. Open a channel's details and add it to Favorites to see it here."
        }
        if !searchText.isEmpty {
            return "No channel matches “\(searchText)”."
        }
        return "This playlist loaded but has no channels stored yet. Pull to refresh to try again."
    }

    // MARK: - The grid

    /// Window start: the start of the previous hour, so now sits one
    /// hour into the ruler and the Now button has somewhere to go.
    private func windowStart(now: Date) -> Date {
        let hourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        return Calendar.current.date(byAdding: .hour, value: -1, to: hourStart) ?? hourStart
    }

    private func hourLabel(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "h a"
        return formatter.string(from: date)
    }

    private func guideGrid(now: Date) -> some View {
        let start = windowStart(now: now)
        let totalWidth = CGFloat(hoursShown) * hourWidth
        let nowX = CGFloat(now.timeIntervalSince(start)) / 3600 * hourWidth
        return HStack(spacing: 0) {
            // Pinned channel column — outside the horizontal scroll view,
            // so it never scrolls away sideways.
            VStack(spacing: 0) {
                Color.clear.frame(height: rulerHeight)
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleChannels) { channel in
                            channelCell(channel)
                                .id(channel.key)
                        }
                    }
                }
                .scrollPosition(id: $rowScrollID)
            }
            .frame(width: channelColumnWidth)

            Divider()

            // Time ruler + programme grid, scrolling horizontally together.
            ScrollView(.horizontal, showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 0) {
                            ForEach(0..<hoursShown, id: \.self) { hour in
                                let hourDate = Calendar.current.date(
                                    byAdding: .hour, value: hour, to: start) ?? start
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(hourLabel(for: hourDate))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Rectangle()
                                        .fill(Color.secondary.opacity(0.4))
                                        .frame(height: 1)
                                }
                                .frame(width: hourWidth, height: rulerHeight, alignment: .bottomLeading)
                                .id("hour-\(hour)")
                            }
                        }
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(spacing: 0) {
                                ForEach(visibleChannels) { channel in
                                    programmeRow(channel, width: totalWidth, now: now)
                                        .id(channel.key)
                                }
                            }
                        }
                        .scrollPosition(id: $rowScrollID)
                        .refreshable { await refreshAll() }
                    }
                    // Red now-line, in the ruler's coordinate system.
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .offset(x: nowX, y: rulerHeight)
                }
            }
            .scrollPosition(id: $hourScrollID)
        }
    }

    private func channelCell(_ channel: GuideChannel) -> some View {
        VStack(spacing: 0) {
            Button { selectedChannel = channel } label: {
                HStack(spacing: 8) {
                    AsyncImage(url: URL(string: channel.logoURL)) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        Image(systemName: "tv")
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.name)
                            .font(.subheadline)
                            .lineLimit(2)
                        Text(channel.categories.first ?? "Uncategorised")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: rowHeight, alignment: .leading)
            }
            .buttonStyle(.plain)
            Divider()
        }
    }

    private func programmeRow(_ channel: GuideChannel, width: CGFloat, now: Date) -> some View {
        VStack(spacing: 0) {
            Button { selectedChannel = channel } label: {
                programmeCell(channel, width: width, now: now)
            }
            .buttonStyle(.plain)
            Divider()
        }
    }

    /// The programme slot for one channel: the programme playing now
    /// with its progress bar and minutes left, the next programme
    /// when nothing is on yet, "Loading…" while its playlist's guide
    /// is still downloading, or "Unknown" when its playlist declares
    /// no guide at all.
    private func programmeCell(_ channel: GuideChannel, width: CGFloat, now: Date) -> some View {
        Group {
            if let current = currentProgramme(for: channel, now: now) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(current.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(current.minutesLeft(from: now)) min left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: current.progress(at: now))
                        .progressViewStyle(.linear)
                }
                .padding(.horizontal, 8)
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.accentColor.opacity(0.08))
            } else if let next = nextProgramme(for: channel, now: now) {
                HStack(spacing: 0) {
                    Text("Next: \(next.title) · \(hourLabel(for: next.start))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.leading, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
            } else if isEpgLoading(for: channel) {
                HStack(spacing: 0) {
                    Text("Loading…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
            } else {
                HStack(spacing: 0) {
                    Text("Unknown")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
            }
        }
    }

    // MARK: - Programme lookup

    /// Stored programmes grouped by normalised channel id, so a
    /// guide's "ABC.us@SD" finds a channel whose tvg-id is "ABC.us".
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
        programmes(for: channel)
            .filter { $0.start > now }
            .min(by: { $0.start < $1.start })
    }

    /// True when this channel's playlist declares a guide that has
    /// never loaded and is not known to have failed — i.e. its
    /// programmes are genuinely still on their way, not absent.
    private func isEpgLoading(for channel: GuideChannel) -> Bool {
        guard isEpgLoading,
              let playlist = livePlaylists.first(where: { $0.slug == channel.playlistSlug }),
              !playlist.epgURL.isEmpty,
              playlist.epgLastFetchedAt == nil,
              playlist.epgLastFetchError == nil
        else { return false }
        return true
    }

    // MARK: - Loading

    /// Fetch any enabled live playlist that has no stored channels yet.
    private func loadMissingChannels() async {
        let missing = livePlaylists.filter { playlist in
            !channels.contains { $0.playlistSlug == playlist.slug }
                && playlist.lastFetchedAt == nil
        }
        guard !missing.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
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

    private func refreshAll() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        await PlaylistLoader.refreshAll(livePlaylists, context: modelContext)
        if let failed = livePlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        // Pull-to-refresh also forces a fresh guide download.
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshAll(livePlaylists, context: modelContext, force: true)
    }

    /// Fetch the guides of playlists that have never loaded one.
    /// Throttled inside EpgLoader, so opening the Guide does not
    /// re-download a guide on every launch.
    private func loadMissingEpg() async {
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshMissing(livePlaylists, context: modelContext)
    }

    // MARK: - Favorites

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
}

/// Channel details, with a Play button that opens the native player
/// (Checkpoint 3). The stream plays through the local proxy on the
/// device, with the headers the channel's playlist declared.
struct ChannelDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let channel: GuideChannel
    let isFavorite: Bool
    let nowPlaying: EpgProgramme?
    let onToggleFavorite: () -> Void

    @State private var showPlayer = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        AsyncImage(url: URL(string: channel.logoURL)) { image in
                            image.resizable().scaledToFit()
                        } placeholder: {
                            Image(systemName: "tv").font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(channel.name).font(.headline)
                            Text(channel.categories.joined(separator: " · "))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if !channel.country.isEmpty {
                                Text(channel.country.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button {
                        showPlayer = true
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(channel.origins.isEmpty)
                    if channel.origins.count > 1 {
                        Text("\(channel.origins.count) sources — the player tries them in order if one fails.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if channel.origins.isEmpty {
                        Text("This channel has no stream address saved.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Stream") {
                    Text(channel.streamURL)
                        .font(.caption)
                        .textSelection(.enabled)
                    if !channel.referer.isEmpty {
                        LabeledContent("Referer", value: channel.referer)
                    }
                    if !channel.userAgent.isEmpty {
                        LabeledContent("User-Agent", value: channel.userAgent)
                    }
                }
                Section {
                    Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                        onToggleFavorite()
                    }
                }
                if let nowPlaying {
                    Section("Now playing") {
                        Text(nowPlaying.title)
                            .font(.subheadline)
                        if !nowPlaying.desc.isEmpty {
                            Text(nowPlaying.desc)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(nowPlaying.minutesLeft()) min left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $showPlayer) {
                PlayerView(channel: channel)
            }
        }
    }
}

#Preview {
    GuideView()
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self], inMemory: true)
}
