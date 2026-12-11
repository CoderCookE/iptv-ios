// TVRootView.swift
//
// The Apple TV navigation shell — M11a of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan).
//
// Before M11 the TV app was one screen: TVApp presented
// the Guide directly, and the Guide carried the launch
// sequence, the player presentation, and the source
// sheets in its own body. This root is where those
// app-level pieces live now, exactly once:
//
//   - The tab bar. Tabs appear only when they work
//     (the slice plan's rule — no placeholder tab that
//     looks broken for two slices): Guide + Settings in
//     M11a, Search arrived with M11b, On Demand with
//     M11c. `TVTab` below is the one place a slice slots
//     its tab in. The app always opens on the Guide:
//     the iPhone remembers its last tab, but a TV app
//     that reopens inside Settings because that is where
//     the remote was left is a worse surprise at ten
//     feet than one extra click.
//   - The launch sequence, moved out of the Guide
//     unchanged in order: the one-time setup copy, the
//     Default profile ensure, iCloud settings sync, then
//     the gated missing load. In the Guide it re-ran its
//     .task on every appearance and leaned on the gate;
//     at the root a tab switch cannot re-run it at all,
//     and the gate stays as the belt to that braces
//     (the root's own .task re-runs if the scene is
//     rebuilt).
//   - Full-screen player presentation, through
//     TVPlaybackPresenter: any tab hands it a channel
//     key, the root resolves the play data and presents
//     the player the routing rule picks, over the tab
//     bar. Menu/back dismisses the cover exactly as it
//     dismissed the Guide's — playback itself is done
//     work, not M11 work.
//
// The load signals (TVLoadSignals) live here too: the
// TV runner's callbacks were never wired before M11,
// because the Guide's whole-catalog @Query republished
// everything and hid the need. Value-based surfaces
// (M11b onward) rebuild when a load finishes or a
// playlist lands, and these two counters are that news
// — the same pair, with the same meanings, as the
// iPhone's GuideServicesV2 epochs. GuideServicesV2
// itself is iOS-gated (it carries the preload holder),
// so the TV keeps the two counters without it.
//
// Focus, first-class: the system tab bar owns tab focus
// (up from a tab's content reaches it, Menu returns to
// it — tvOS behaviour, not reimplemented), each tab
// claims its own initial focus, and nothing here is
// focusable except the tabs themselves, so the shell
// can never trap the remote.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

/// The TV tabs, in tab-bar order. A slice adds its case
/// here and its tab in TVRootView's TabView, in the same
/// commit as the surface itself (M11b: Search; M11c: On
/// Demand, between Guide and Search or wherever its
/// surface reads best — the enum order is documentation,
/// the TabView order is the UI).
enum TVTab: String, Hashable {
    case guide
    case onDemand
    case search
    case settings

    var title: String {
        switch self {
        case .guide: return "Guide"
        case .onDemand: return "On Demand"
        case .search: return "Search"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .guide: return "list.bullet.rectangle"
        case .onDemand: return "film.stack"
        case .search: return "magnifyingglass"
        case .settings: return "gear"
        }
    }
}

/// The two signals the load runner raises into the view
/// layer — the TV spelling of GuideServicesV2's epochs
/// (see the file header). Owned by TVApp beside the
/// runner it observes, injected as an environment
/// object; a surface keys its rebuild on these plus its
/// own inputs and never polls the store.
@MainActor
final class TVLoadSignals: ObservableObject {
    /// Bumped when a load flow finishes (see
    /// GuideLoadRunner.onLoadsFinished): rows may have
    /// been updated in place without any count changing,
    /// so value surfaces rebuild.
    @Published private(set) var refreshEpoch = 0
    /// Bumped as each playlist inside a load flow lands
    /// (see GuideLoadRunner.onPlaylistLoaded). Monotonic
    /// for the session, so at rest it is a stable scan
    /// input; mid-load it is the tick that lets channels
    /// pop in per playlist rather than per flow.
    @Published private(set) var loadProgressTick = 0
    /// The Guide's own mid-load tick (LoadVisibilityGateV2
    /// — the categories sidebar on a resumed load, Eric
    /// Dec 10; the iPhone Guide's guideTick, same signal).
    @Published private(set) var guideTick = 0

    init(runner: GuideLoadRunner) {
        runner.onLoadsFinished = { [weak self] in
            self?.refreshEpoch += 1
        }
        runner.onPlaylistLoaded = { [weak self] _ in
            self?.loadProgressTick += 1
        }
        runner.onGuideCatalogChanged = { [weak self] _ in
            self?.guideTick += 1
        }
    }
}

/// One film play, resolved: the play data, where to
/// resume (nil = from the beginning), the source the
/// user named if any, and the engine the session rule
/// picked. The token makes each presentation its own
/// cover item — Play, Menu, Resume on the same film
/// must present again, not match the dismissed item.
struct TVFilmPlay {
    let data: FilmPlayDataV2
    let resumeFrom: Double?
    let preferredSourceURL: String?
    let engine: PlaybackEngine
    let token = UUID()
}

/// Something chosen for playback, with its play data
/// already resolved: the full-screen cover's item, so
/// the player views receive values and never touch the
/// store. One cover for live and film (M11c) — two
/// fullScreenCover modifiers on one TabView is a
/// presentation fight nobody needs, and one seam is
/// what keeps four player models from ever playing
/// over each other.
enum TVPlaySelection: Identifiable {
    /// The tap, on screen before the store answers
    /// (Dec 11, 2026 zombie presentation): name,
    /// spinner, Cancel. Resolving first and presenting
    /// after left the remote free to navigate away, and
    /// the channel popped in later over wherever Eric
    /// had got to.
    case opening(PlayOpeningV2)
    // The request token rides the resolved cases too,
    // so shell -> player is ONE cover item changing its
    // content, never a dismiss-and-represent the system
    // can drop or animate through the tab bar.
    case live(ChannelPlayDataV2, Int)
    case film(TVFilmPlay, Int)

    var id: String {
        switch self {
        case .opening(let opening): return "play|\(opening.token)"
        case .live(_, let token): return "play|\(token)"
        case .film(_, let token): return "play|\(token)"
        }
    }
}

/// The opening shell: what a Select shows in the same
/// beat, while PlaybackService resolves origins and
/// auth. One focusable button, so focus has somewhere
/// sane to land, and Menu is the same escape every
/// player has - both retire the request, so a slow
/// resolution can never present after either.
struct TVPlayOpeningView: View {
    let opening: PlayOpeningV2
    let onCancel: () -> Void
    @FocusState private var cancelFocused: Bool

    var body: some View {
        // Solid black, the player's own background (Eric,
        // Dec 11, 2026: "when it's opening the channel
        // it's weird that the background is transparent").
        // The shell had no background at all, so the cover
        // floated the spinner over the Guide like a ghost;
        // opening a channel should look like the player
        // loading, because that is what it is.
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 28) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text(opening.title.isEmpty
                     ? "Opening…" : "Opening \(opening.title)…")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Button("Cancel") { onCancel() }
                    .focused($cancelFocused)
            }
            .padding(60)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { cancelFocused = true }
        .onExitCommand { onCancel() }
    }
}

/// The one seam every tab plays through — a live
/// channel (M11a) or a film (M11c): hand it a key, it
/// resolves the play data (one indexed fetch in
/// PlaybackService, auth resolved at play time, header
/// overrides honoured there) and publishes the
/// selection the root's cover presents. A second play
/// while one is resolving wins, whichever kind it is —
/// the generation counter drops the superseded
/// resolution, so a slow fetch can never present what
/// the user already moved past. Film routing is the
/// shared session rule (TVFilmRoutingLogic); the
/// iPhone's PlaybackCenterV2 is not dragged in — it
/// carries sheets and a mini-player the TV does not
/// have.
@MainActor
final class TVPlaybackPresenter: ObservableObject {
    @Published var selection: TVPlaySelection?

    private let service: PlaybackService
    /// The shared pending-play gate (PlayRequestGateV2):
    /// supersede, cancel and walk-away all retire a
    /// token, and a retired token presents nothing.
    private var gate = PlayRequestGateV2()

    init(container: ModelContainer) {
        self.service = PlaybackService(container: container)
    }

    /// The user left a pending play: Cancel or Menu on
    /// the opening shell, a tab change, a profile
    /// switch. A player already standing is not this
    /// call's to close - only the shell goes.
    func cancelPendingPlay() {
        gate.cancelPending()
        if case .opening = selection { selection = nil }
    }

    /// May a resolution replace its shell? The token
    /// must still be current AND the shell it opened
    /// must still be standing - a cover the system
    /// dismissed under us (Menu with no handler run, a
    /// scene rebuild) leaves selection nil, and nil is
    /// not an invitation to pop in later.
    private func shellStanding(_ token: Int) -> Bool {
        guard gate.isCurrent(token),
              case .opening(let opening) = selection
        else { return false }
        return opening.token == token
    }

    func play(channelKey: String, name: String = "") {
        let token = gate.begin()
        selection = .opening(PlayOpeningV2(token: token, title: name))
        Task {
            let data = await service.channelPlayData(channelKey: channelKey)
            guard shellStanding(token) else { return }
            gate.finish(token)
            selection = .live(data, token)
        }
    }

    func playData(channelKey: String) async -> ChannelPlayDataV2 {
        await service.channelPlayData(channelKey: channelKey)
    }
    func play(data: ChannelPlayDataV2) {
        let token = gate.begin()
        gate.finish(token)
        selection = .live(data, token)
    }

    /// Play a film: fetch its play data under the
    /// caller's enabled set (the tab's filter set — the
    /// same set the catalog was loaded with), route it,
    /// present it. `resumeFrom` is the saved position
    /// for a Resume selection, nil for Play;
    /// `preferredSourceURL` names the source row the
    /// user picked, if any. The opening shell stands
    /// from the tap, exactly as a channel's does - a
    /// film fetch on the A8 is the same race.
    func playFilm(
        filmKey: String,
        enabledSourceIds: Set<String>,
        resumeFrom: Double?,
        preferredSourceURL: String? = nil,
        title: String = ""
    ) {
        let token = gate.begin()
        selection = .opening(PlayOpeningV2(token: token, title: title))
        Task {
            let data = await service.filmPlayData(
                filmKey: filmKey,
                enabledSourceIds: enabledSourceIds,
                vpnDetected: VpnMonitor.shared.isVpnDetected)
            guard shellStanding(token) else { return }
            gate.finish(token)
            selection = .film(TVFilmPlay(
                data: data,
                resumeFrom: resumeFrom,
                preferredSourceURL: preferredSourceURL,
                engine: TVFilmRoutingLogic.presentationEngine(
                    sources: data.sources,
                    preferredSourceURL: preferredSourceURL)), token)
        }
    }
}

struct TVRootView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query private var profiles: [ViewingProfileV2]
    @EnvironmentObject private var runner: GuideLoadRunner

    /// The TV store, handed down by TVApp: services are
    /// built on it, never on a view's context.
    let container: ModelContainer

    @StateObject private var presenter: TVPlaybackPresenter
    /// The profile window's holder (ProfilePreloadV2):
    /// owns the models the tabs read, so what the loading
    /// screen loaded is what landing shows.
    @StateObject private var preload: TVProfilePreloadV2
    @State private var selection: TVTab = .guide
    /// Where Search was entered from, and the Guide's
    /// category there (Dec 10, 2026 global search: your
    /// category first, on a platform where search is its
    /// own tab). Settings never becomes the origin.
    @State private var searchOriginTab: TVTab = .guide
    @State private var guideCategory: String?
    /// Appearance gate for the launch load (see
    /// AppearanceLoadGate.swift in the shared sources).
    @State private var loadGate = AppearanceLoadGate()
    /// Cold launch asks who is watching (Dec 10, 2026);
    /// warm resume keeps the session because this state
    /// lives as long as the process does.
    @State private var profileChosen = false

    init(container: ModelContainer) {
        self.container = container
        _presenter = StateObject(wrappedValue: TVPlaybackPresenter(container: container))
        _preload = StateObject(wrappedValue: TVProfilePreloadV2(container: container))
    }

    var body: some View {
        Group {
            if profileChosen {
                tabs
            } else {
                TVProfileGateView(preload: preload) { profileChosen = true }
            }
        }
        .task { await launchOnce() }
        .onReceive(NotificationCenter.default.publisher(
            for: .iptvSwitchProfileRequested)) { _ in
            presenter.cancelPendingPlay()
            presenter.selection = nil
            profileChosen = false
        }
        .overlay(alignment: .topTrailing) {
            if profileChosen, let profile = ProfileStoreV2.activeProfile(profiles: profiles) {
                Button {
                    presenter.cancelPendingPlay()
                    presenter.selection = nil
                    profileChosen = false
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(Color.accentColor.opacity(0.9))
                                .frame(width: 48, height: 48)
                            Text(String(profile.name.prefix(1)).uppercased())
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        Text(profile.settings.kind == .kids
                            ? "\(profile.name) (Kids)" : profile.name)
                            .font(.system(size: 24, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .padding(.top, 24)
                .padding(.trailing, 48)
            }
        }
    }

    private var tabs: some View {
        TabView(selection: $selection) {
            TVGuideView(container: container, selectedCategory: $guideCategory,
                        model: preload.guideModel)
                .tabItem { Label(TVTab.guide.title, systemImage: TVTab.guide.systemImage) }
                .tag(TVTab.guide)
            TVOnDemandView(container: container, model: preload.onDemandModel)
                .tabItem { Label(TVTab.onDemand.title, systemImage: TVTab.onDemand.systemImage) }
                .tag(TVTab.onDemand)
            TVSearchView(
                container: container, originTab: searchOriginTab,
                guideCategory: guideCategory)
                .tabItem { Label(TVTab.search.title, systemImage: TVTab.search.systemImage) }
                .tag(TVTab.search)
            TVSettingsView(container: container)
                .tabItem { Label(TVTab.settings.title, systemImage: TVTab.settings.systemImage) }
                .tag(TVTab.settings)
        }
        .environmentObject(presenter)
        .onChange(of: selection) { old, new in
            // A tab change is walking away (Dec 11, 2026):
            // a play still resolving for the old tab may
            // not pop in over the new one. The shell
            // normally makes this unreachable; this is the
            // belt to that braces.
            presenter.cancelPendingPlay()
            if new == .search, old == .guide || old == .onDemand {
                searchOriginTab = old
            }
        }
        .fullScreenCover(item: $presenter.selection) { play in
            // The engine picks the player. Live: the same
            // LivePlaybackRouting rule the iPhone applies
            // (a first origin that is a .ts stream plays
            // in VLC, everything else native) — unchanged
            // from the Guide's cover. Film (M11c): the
            // session engine the presenter resolved from
            // the sources' stored routing verdicts.
            switch play {
            case .opening(let opening):
                TVPlayOpeningView(opening: opening) {
                    presenter.cancelPendingPlay()
                }
            case .live(let data, _):
                if LivePlaybackRouting.engine(forOrigins: data.origins) == .vlc {
                    TVVlcPlayerView(data: data)
                } else {
                    TVPlayerView(data: data)
                }
            case .film(let film, _):
                if film.engine == .vlc {
                    TVVlcFilmPlayerView(play: film)
                } else {
                    TVFilmPlayerView(play: film)
                }
            }
        }
    }

    /// Playlists feeding the Guide for the active
    /// profile — the launch load's targets. User-scale
    /// rows only; the catalog is never read here.
    /// The enabled live playlists, read from the store at the
    /// launch load's boundary (see the call site: the
    /// seed and the setup copy both write in their own
    /// contexts during this same sequence). Profiles are
    /// re-read too, for the same reason. User-scale rows
    /// only, once per launch.
    private func launchLivePlaylists() -> [PlaylistV2] {
        let rows = (try? modelContext.fetch(FetchDescriptor<PlaylistV2>(
            sortBy: [SortDescriptor(\.createdAt)]))) ?? playlists
        let profileRows = (try? modelContext.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? profiles
        let profile = ProfileStoreV2.activeProfile(profiles: profileRows)
        return rows.filter {
            ProfileStoreV2.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive
        }
    }

    /// The launch sequence, once for the app (see the
    /// file header). Order is the M10 Guide's, kept: each
    /// step reads what the step before it guaranteed.
    private func launchOnce() async {
        // The one-time setup copy first (B.6, M10): the
        // TV's own v1-era playlists / profiles / provider
        // prefs carry into its v2 store before anything
        // reads them — the service reads this sandbox's
        // legacy store file, and its done marker makes
        // every later launch a no-op.
        _ = await SetupCopyService(container: container).copyIfNeeded()
        // Profiles share the playlists; the Default
        // profile must exist before any tab reads which
        // sources are switched on for it — same as
        // ContentView on iPhone.
        ProfileStoreV2.ensureDefaultProfile(context: modelContext)
        LaunchSafetyCenterV2.shared.runOrDefer {
            WatchHistoryV2.migrateSharedHistory(context: ModelContext(container))
            FavoritesProfileV2.migrateSharedFavorites(context: ModelContext(container))
            KeychainHelper.migrateSecretsToICloud(playlistSlugs:
                ((try? ModelContext(container).fetch(FetchDescriptor<PlaylistV2>())) ?? []).map(\.slug))
        }
        // The demo seed, at last on TV too (Eric, Dec 10,
        // 2026: "the Apple TV version should have the same
        // sample play list behavior as the iOS version").
        // This was the real gap: the 51-row catalogue in
        // Settings -> Sources was already the shared
        // SampleCatalogueV2, but seedIfEmpty was called
        // only from ProfileGateView, which is iOS-gated -
        // so a fresh iPhone opened with Free-TV and the
        // Internet Archive feature films already in its
        // store and a fresh TV opened on "No sources yet".
        // Same service, same both-empty guard, same two
        // rows, same slugs, and the iPhone's order: after
        // the setup copy (a copied install is not empty),
        // before iCloud sync starts (the iPhone seeds in
        // the gate, sync starts in the gate too - a fresh
        // device with cloud sources gets the samples and
        // then its real sources, on both platforms, and
        // the samples are ordinary removable rows).
        // Awaited, so the missing load below can see the
        // seeded Free-TV row. The Archive row's titles are
        // NOT fetched here, exactly as on iPhone: seeding
        // inserts rows, On Demand's missing-load bar
        // offers the 30k-film fetch, and nothing downloads
        // a catalogue nobody asked for. Kids profiles need
        // no special case: the seed is Free-TV (no adult
        // groups) plus public-domain films, and
        // KidsRestrictionV2 is captured by every catalog
        // filter at construction, so an approved-only
        // profile shows none of it until a parent approves
        // it - sample rows are not an exemption.
        _ = await SampleSeedService(container: container).seedIfEmpty()
        // iCloud settings sync, in the gate (Dec 11, 2026
        // fresh-install profiles: the TV already started
        // sync beside its gate, which is why only the
        // iPhone showed Default-only; both gates share the
        // one entry now). A seed-only TV waits the same
        // bounded beat for synced profiles before the
        // launch loads below - the gate is already on
        // screen and its query updates in place, focus
        // included, so the wait delays background work,
        // never the remote.
        await ICloudSettingsSync.shared.startForProfileGate(
            context: ModelContext(container))
        // Everything suspect - grouping, interrupted
        // loads, stale guides, the missing load - goes
        // through safe mode whole (LaunchSafetyV2): a
        // normal launch runs it now, a launch after a
        // dead one shows the Guide from stored rows and
        // waits for Resume.
        LaunchSafetyCenterV2.shared.runOrDefer {
            Task { await launchBackgroundWork() }
        }
    }

    private func launchBackgroundWork() async {
        // Series grouping: background and resumable, never
        // a gate; TV flips to show cards whole when the
        // first pass completes (SeriesGroupingV2).
        SeriesGroupingCenterV2.shared.start(container: container)
        // Once per root lifetime: the runner itself
        // decides what is missing (never-fetched
        // playlists, never-loaded guides); the targets
        // are simply the enabled live sources. The
        // explicit Refresh button never consults the
        // gate. `guideIsEmpty` is "nothing has ever been
        // fetched" — the M10 Guide passed its programmes
        // @Query's emptiness, and the root must not query
        // the catalog to answer a loading-spinner
        // question; the playlist stamps say it at
        // user scale (a source that fetched once has
        // stored channels to show behind the load).
        // Interrupted loads first (Dec 10, 2026), the
        // shared runner's checkpoint resume — including a
        // stamped playlist whose refresh died mid-file,
        // which the missing load below excludes, and the
        // one-time heal of a pre-checkpoint partial store.
        // Twice-stopped loads stay held through Resume
        // (LaunchSafetyV2): the automatic loads skip,
        // grouping and the stored Guide carry on, and a
        // manual Refresh is still Eric's to press.
        guard !BulkJobHoldV2.isHeld(BulkJobV2.loads) else { return }
        await runner.resumeInterruptedLoads()
        await runner.refreshStaleGuides()
        await BulkWorkPauseV2.waitOutPlayback()
        if loadGate.shouldLoad(forKey: "loadMissing") {
            // Fetched fresh, not the @Query snapshot this
            // view was built with: the seed above may have
            // inserted Free-TV seconds ago in another
            // context, and a stale empty target list would
            // leave a fresh TV seeded but never loaded -
            // the same race the iPhone closed by awaiting
            // the seed before its preload snapshot.
            let targets = launchLivePlaylists()
            runner.startLoad(
                for: targets,
                guideIsEmpty: targets.allSatisfy { $0.lastFetchedAt == nil })
            if !Task.isCancelled { loadGate.markLoaded("loadMissing") }
        }
    }
}
#endif // os(tvOS)
