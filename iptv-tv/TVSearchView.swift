// TVSearchView.swift
//
// The Apple TV Search tab — M11b of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan).
//
// Its own tab because that is the tvOS idiom: the system
// search field and remote keyboard own the top of the
// screen, results below, Menu back to the tab bar. A
// search field squeezed into the Guide header would
// fight the grid for focus on every visit.
//
// The data path is the Guide's, through this tab's own
// TVChannelListModel (own scan cache, own pages): the
// typed query goes into the catalog filter — channel
// names via the stored nameSearch, programme titles via
// the service's bounded programme search feeding
// programmeTvgKeys, exactly the iPhone Guide's two
// halves — and results page over the key list. Nothing
// filters rows in a view body, and an empty query scans
// nothing at all: a 100k-channel store is never scanned
// to fill a screen nobody typed into yet
// (TVSearchLogic).
//
// Keystrokes are debounced before either service call:
// the remote keyboard reports text as it changes, and a
// scan per character over a large panel is work nobody
// asked for. The .task(id:) cancellation does the rest —
// a superseded scan's result is discarded by the model.
//
// Results are rows, not a grid: what a searcher needs is
// the channel, what is on it now, and Select to play
// (hold Select to favourite, as in the Guide). The
// now/next line reads the same window store shape, one
// fetch per result version.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVSearchView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query private var profiles: [ViewingProfileV2]
    @Query private var favorites: [FavoriteV2]
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @EnvironmentObject private var signals: TVLoadSignals
    @EnvironmentObject private var presenter: TVPlaybackPresenter

    let container: ModelContainer

    @StateObject private var model: TVChannelListModel
    @StateObject private var windowStore = GuideWindowStoreV2()

    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false

    @State private var searchText = ""
    /// Normalised channel ids whose programme titles match
    /// the current query, from the service's bounded
    /// search. The epoch is what re-runs the rebuild when
    /// a finished programme search changes the set (the
    /// iPhone Guide's pair).
    @State private var programmeTvgKeys: Set<String> = []
    @State private var programmeEpoch = 0
    /// The query whose results are on screen, so a new
    /// query still being scanned says so instead of
    /// showing the previous query's rows as its own.
    /// The QUERY, not the full derived key: a favourite
    /// toggled in the results or a load landing rebuilds
    /// the same query underneath, and those rows stay up
    /// while it does (a reload never blanks content).
    @State private var completedQuery: String?
    @State private var now = Date()

    init(container: ModelContainer) {
        self.container = container
        _model = StateObject(wrappedValue: TVChannelListModel(container: container))
    }

    private var livePlaylists: [PlaylistV2] {
        TVChannelSurface.livePlaylists(playlists: playlists, profiles: profiles)
    }

    private var favoriteKeys: Set<String> { Set(favorites.map(\.key)) }

    private var query: String { TVSearchLogic.query(searchText) }

    private var derivedKey: String {
        TVChannelSurface.derivedKey(
            signals: signals,
            searchProgrammesEpoch: programmeEpoch,
            searchText: query,
            adultVisible: adultVisible,
            favoritesCount: favorites.count,
            slugs: livePlaylists.map(\.slug))
    }

    private var vpnLockedSlugs: Set<String> {
        guard !VpnMonitor.shared.isVpnDetected else { return [] }
        return Set(playlists.filter { $0.vpnOnly }.map(\.slug))
    }

    private var epgLoadingSlugs: Set<String> {
        Set(center.progressBySlug.compactMap { slug, progress in
            progress.stage == .loadingGuide ? slug : nil
        })
    }

    private var windowStart: Date { GuideWindowMath.windowStart(for: now) }

    private var windowKey: String {
        "\(model.channelsVersion)|\(Int(windowStart.timeIntervalSince1970))"
            + "|\(epgLoadingSlugs.sorted().joined(separator: ","))"
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Search")
                .searchable(text: $searchText, prompt: "Search channels and programmes")
        }
        .task(id: searchText) {
            await updateProgrammeMatches()
        }
        .task(id: derivedKey) {
            guard TVSearchLogic.isActive(searchText), !livePlaylists.isEmpty else {
                return
            }
            // Debounce the keyboard: the next character
            // cancels this task and restarts the wait, so
            // the scan runs for the query the user settled
            // on, not every prefix of it.
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
            } catch {
                return
            }
            let key = derivedKey
            await model.rebuild(
                key: key,
                filter: TVGuideFilterLogic.filter(
                    slugs: livePlaylists.map(\.slug),
                    adultVisible: adultVisible,
                    searchQuery: query,
                    programmeTvgKeys: programmeTvgKeys),
                refreshEpoch: signals.refreshEpoch,
                loadProgressTick: signals.loadProgressTick,
                loadInFlight: runner.isLoading || runner.isLoadingMissing)
            guard !Task.isCancelled else { return }
            completedQuery = query
        }
        .task(id: windowKey) {
            guard !model.rows.isEmpty else { return }
            await windowStore.loadIfNeeded(
                GuideWindowSignatureV2(
                    channelIds: model.rows.map(\.tvgKey),
                    windowStart: windowStart,
                    hoursShown: TVGuideGridMath.fetchedHours,
                    epgLoadingSlugs: epgLoadingSlugs,
                    channelsVersion: model.channelsVersion),
                service: model.catalog)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                now = Date()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if livePlaylists.isEmpty {
            ContentUnavailableView {
                Label("No sources yet", systemImage: "tv.slash")
            } description: {
                Text("Add a source or load a sample in the Guide or Settings tab, then search its channels here.")
            }
        } else if !TVSearchLogic.isActive(searchText) {
            ContentUnavailableView {
                Label("Search channels and programmes", systemImage: "magnifyingglass")
            } description: {
                Text("Type a channel name, or the name of a programme on in the next few hours.")
            }
        } else if completedQuery != query {
            VStack(spacing: 20) {
                ProgressView()
                Text("Searching for “\(query)”…")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.rows.isEmpty {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } description: {
                Text("No channel or upcoming programme matches “\(query)” in the sources that are switched on.")
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(model.matchingCount) \(model.matchingCount == 1 ? "channel" : "channels") for “\(query)”")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 10) {
                        ForEach(model.rows) { row in
                            resultRow(row)
                                .onAppear { model.rowAppeared(row.key) }
                        }
                    }
                    .padding(.vertical, 8)
                }
                .focusSection()
            }
            .padding(.horizontal, 48)
        }
    }

    private func resultRow(_ row: ChannelRow) -> some View {
        let locked = vpnLockedSlugs.contains(row.playlistSlug)
        let programmes = windowStore.programmes(for: row.tvgKey)
        let nowNext = TVNowNextLogic.nowNext(programmes: programmes, now: now)
        return Button {
            // Locked rows stay focusable and explain
            // themselves; Select does not play them (the
            // Guide grid's rule, the models' refusal as
            // backstop).
            if !locked { presenter.play(channelKey: row.key) }
        } label: {
            HStack(spacing: 20) {
                CachedPosterImage(
                    urlString: row.logoURL,
                    width: 96, height: 72,
                    placeholderSystemImage: "tv")
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(row.name)
                            .font(.title3)
                            .bold()
                            .lineLimit(1)
                        if favoriteKeys.contains(row.key) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(.yellow)
                        }
                        if locked {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.red)
                        }
                        Text(IngestProjection.keys(in: row.categoryKeys).first ?? "Uncategorized")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if locked {
                        Text(VpnMonitor.vpnRestrictedMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else if let current = nowNext.current {
                        Text("Now: \(current.title) · until \(TVTimeFormat.time.string(from: current.end))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let next = nowNext.next {
                        Text("Next: \(next.title) · \(TVTimeFormat.time.string(from: next.start))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(epgLoadingSlugs.contains(row.playlistSlug)
                            ? "Loading…" : "Unknown")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
        }
        .buttonStyle(TVRowButtonStyle())
        .contextMenu {
            if !locked {
                Button("Play") { presenter.play(channelKey: row.key) }
            }
            Button(favoriteKeys.contains(row.key)
                ? "Remove favorite" : "Add favorite") {
                TVChannelSurface.toggleFavorite(
                    row, favorites: favorites, context: modelContext)
            }
        }
    }

    /// The programme-title half, debounced a beat shorter
    /// than the scan so its keys usually land first and
    /// the epoch rebuild is the only second scan — and
    /// only when the set actually changed (the iPhone
    /// Guide's rule).
    private func updateProgrammeMatches() async {
        guard TVSearchLogic.isActive(searchText) else {
            if !programmeTvgKeys.isEmpty {
                programmeTvgKeys = []
                programmeEpoch += 1
            }
            return
        }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
        } catch {
            return
        }
        let keys = await model.programmeTvgKeys(query: query, now: Date())
        guard !Task.isCancelled else { return }
        if keys != programmeTvgKeys {
            programmeTvgKeys = keys
            programmeEpoch += 1
        }
    }
}
#endif // os(tvOS)
