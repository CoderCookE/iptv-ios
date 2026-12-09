// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// ProfileGateView.swift
//
// The profile picker, shown at every cold launch.
//
// The picker used to be a first-launch-only gate: once a
// profile had been chosen, later launches went straight into
// ContentView. It now shows on EVERY cold launch — fresh
// install, upgrade and normal launches alike — with the
// currently active profile checkmarked; one tap on any profile
// enters the app with that profile active (the same
// ProfileStore.switchProfile Settings uses), and the Add
// profile flow is unchanged.
//
// The picker doubles as the launch warm-up screen: while it is
// up, the gate starts the app preload for the active profile
// (see AppPreload.swift) — the Guide's first scan and page and
// On Demand's first film page, all read from the local store.
//
// Tapping a profile shows a brief loading screen, which waits
// for the CHOSEN profile's preload — the picker's preload when
// he picks the active profile, a fresh one started at the tap
// when he picks a different profile — but only up to a hard cap
// (AppPreload.entryCap, ~6 seconds; see waitForEntry there).
// When the cap expires first, the app enters anyway with
// whatever has landed; the views adopt what exists and finish
// the rest with their normal paths.
//
// Deliberately separate from ContentView: the tab shell keeps
// working exactly as before, and profile switching in Settings
// (ProfileStore.switchProfile) is untouched — the picker just
// calls the same switch, then records the choice.
//
// M5: when the app hands the gate the v2 container, the gate
// ALSO warms the v2 preload (AppPreloadV2) behind the picker,
// the entry wait races THAT preload, and entry runs the B.3
// post-entry sequence on the v2 store instead of v1's
// post-entry dedupe call; ContentView then hosts the v2
// Guide / On Demand. The v1 preload still warms in parallel
// while both layers exist; its post-entry dedupe is
// superseded by the v2 sequence on the v2 path.
//
// M6: the picker itself is v2 when a v2 container was
// handed down — ProfilePickerViewV2 over ViewingProfileV2
// rows, switched through ProfileStoreV2, so the id the
// picker makes active is the id the v2 Guide / On Demand
// read (one profile system on the live path). prepare()
// ensures the v2 Default profile before the v2 preload
// warms. The v1 picker remains only for the no-container
// path (previews).

import SwiftUI
import SwiftData

/// The gate's routing decision, kept as a tiny pure function
/// so the tests can pin it: every cold launch — whatever state
/// the install is in — routes to the picker.
enum ProfileGatePolicy {
    static func showsPicker(profileChosen: Bool, hasActiveProfile: Bool) -> Bool {
        true
    }
}

struct ProfileGateView: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AppSettingsKey.profileChosen) private var profileChosen = false
    /// The v2 store, handed down from the app (M5). When
    /// present, the gate warms the V2 preload behind the
    /// picker, the entry wait races it, the post-entry
    /// sequence runs on it, and ContentView hosts the v2
    /// Guide / On Demand against it. Nil only in previews.
    var rebuildContainer: ModelContainer? = nil
    /// The launch preload, warmed behind the picker and handed
    /// to ContentView (and through it to the Guide / On Demand)
    /// via the environment.
    @StateObject private var preload = AppPreload()
    /// The v2 preload holder, created in prepare() when a
    /// v2 container was handed down.
    @State private var preloadV2: AppPreloadV2?
    @State private var ready = false
    @State private var entered = false
    /// The profile Eric just tapped, while the loading screen
    /// waits for its preload (see beginEntry). Nil on the
    /// picker itself.
    @State private var enteringProfileName: String?

    var body: some View {
        Group {
            if entered {
                ContentView(rebuildContainer: rebuildContainer, rebuildPreload: preloadV2)
            } else if let enteringProfileName {
                ProfileLoadingView(profileName: enteringProfileName)
                    .task {
                        await beginEntry()
                    }
            } else if ready {
                if let rebuildContainer {
                    ProfilePickerViewV2 { profile in
                        profileChosen = true
                        enteringProfileName = profile.name
                    }
                    .modelContainer(rebuildContainer)
                } else {
                    ProfilePickerView { profile in
                        profileChosen = true
                        enteringProfileName = profile.name
                    }
                }
            } else {
                ProgressView("Loading…")
            }
        }
        .overlay(alignment: .bottom) {
            // The build identity, on every pre-entry screen
            // (the initial spinner, the picker, the loading
            // screen) and gone once the app is entered: Eric
            // switches between main and rebuild builds, and
            // between rebuild milestones, and this label is
            // how he tells at a glance which one he is
            // running. An overlay, so the picker's own layout
            // is exactly as it was. The label itself lives in
            // RebuildInfo (Rebuild/RebuildInfo.swift).
            if !entered {
                Text(RebuildInfo.versionLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
        }
        .environmentObject(preload)
        .task {
            prepare()
        }
    }

    /// The loading screen's wait: make sure the preload running
    /// is the CHOSEN profile's (the picker already switched to
    /// it, so the builder now reads it as active — starting is a
    /// no-op when the picker's preload was for this profile, and
    /// restarts it for the chosen one when it wasn't), wait for
    /// it up to the hard cap, then enter regardless of whether
    /// it landed.
    @MainActor
    private func beginEntry() async {
        if let preloadV2 {
            // The v2 path (M5): make sure the running
            // preload is the chosen profile's (a no-op when
            // the picker's warm was already for it), race
            // the entry wait against it, then run the B.3
            // post-entry sequence on the v2 store — dedupe
            // first, the M9 slots after (see AppPreloadV2).
            startV2Preload(preloadV2)
            await preloadV2.waitForEntry()
            entered = true
            Task {
                await preloadV2.runPostEntrySequence()
            }
            return
        }
        if let built = GuidePreloadBuilder.defaultFilter(context: modelContext) {
            preload.start(filter: built.filter, signature: built.signature, context: modelContext)
        }
        // The wait below is for the pending set computed NOW,
        // for the chosen profile (see AppPreload.pendingWork):
        // start() has keyed the running task to that profile,
        // and the task executes exactly this set — backfills,
        // scan, film slice, warm — in dependency order. The set
        // is computed from the store and the landed pieces, not
        // from any earlier run's flag: a session that died
        // mid-backfill shows the backfill pending here, and an
        // instant tap shows everything pending. When the set is
        // empty the task has already finished and the wait is
        // the anti-flash minimum only.
        _ = preload.pendingWork(context: modelContext)
        await preload.waitForEntry()
        entered = true
        // Post-entry hygiene: the film dedupe pass (see
        // FilmDedupe.swift) runs HERE, after entry — never
        // inside the preload. It is store maintenance, not
        // entry readiness: a first pass over a large catalog
        // merges thousands of duplicate groups (a fetch + a
        // save per group) and took minutes, and while it
        // rode inside the preload's backfill step the entry
        // wait could not release the loading screen (Dec 8).
        // An unstructured task, so it outlives this screen;
        // the shared entry point is single-flight, so a film
        // refresh finishing at the same moment joins this
        // run instead of starting a second one. The catalog
        // the tabs read converges moments after entry; a
        // refresh-created duplicate is likewise merged by
        // the refresh's own post-refresh run.
        Task {
            await PlaylistLoader.dedupeFilmsShared(context: modelContext)
        }
    }

    /// Prepare the launch, once: make sure a profile exists to
    /// pick, show the picker, and start the preload for the
    /// active profile. Runs on the main actor (a .task on a View
    /// is main-actor isolated), so the UserDefaults reads and
    /// the profile creation below are safe here.
    @MainActor
    private func prepare() {
        guard !ready else { return }
        // Fresh install: no profile was ever active — create the
        // Default profile so the picker always has at least one
        // row. Upgrade / normal launch: a profile is already
        // active (ensureDefaultProfile also restores the active
        // id if it was ever lost). Either way the picker shows.
        ProfileStore.ensureDefaultProfile(context: modelContext)
        // The v2 Default, ensured on the v2 store BEFORE
        // the v2 preload warms (M6): the picker shows
        // ViewingProfileV2 rows and the preload builders
        // read the active v2 profile, so it must exist
        // first — the same fresh-install guarantee the v1
        // ensure gives the v1 picker.
        if let rebuildContainer {
            ProfileStoreV2.ensureDefaultProfile(context: ModelContext(rebuildContainer))
            // The demo seed (Dec 9, 2026 decision,
            // docs/REBUILD.md): two sample sources on a
            // completely empty v2 store, so a fresh
            // install has something to test with. Fired
            // off here — entry never waits for it; the
            // seed is two row inserts, and the tabs'
            // load bars cover the samples like any
            // not-yet-loaded source.
            Task {
                _ = await SampleSeedService(container: rebuildContainer).seedIfEmpty()
            }
        }
        ready = true
        // Warm the Guide's first scan/page and On Demand's first
        // page for the ACTIVE profile, behind the picker. Local
        // reads only (see AppPreload); entry never waits for it.
        if let built = GuidePreloadBuilder.defaultFilter(context: modelContext) {
            preload.start(filter: built.filter, signature: built.signature, context: modelContext)
        }
        // The v2 warm (M5): the same discipline over the
        // v2 store — the v2 Guide's scan + first page and
        // On Demand's first film slice, built by
        // V2PreloadBuilder from the v2 store and the same
        // persisted settings.
        if let rebuildContainer, preloadV2 == nil {
            let holder = AppPreloadV2(container: rebuildContainer)
            preloadV2 = holder
            startV2Preload(holder)
        }
    }

    /// (Re)start the v2 preload for the currently active
    /// profile: the builders read the v2 store through a
    /// fresh context, and AppPreloadV2.start is a no-op
    /// when the running warm is already for these
    /// signatures.
    @MainActor
    private func startV2Preload(_ holder: AppPreloadV2) {
        guard let rebuildContainer else { return }
        let context = ModelContext(rebuildContainer)
        guard let built = V2PreloadBuilder.guideFilter(context: context) else { return }
        holder.start(
            guideFilter: built.filter, signature: built.signature,
            filmFilter: V2PreloadBuilder.filmFilter(context: context))
    }
}

/// The picker itself: the profiles, a tap to choose one, and
/// the same "Add profile…" flow Settings has. Choosing switches
/// to that profile (ProfileStore.switchProfile, the same call
/// Settings uses) and the gate records the choice, so the app
/// opens on that profile from then on.
struct ProfilePickerView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfile.createdAt) private var profiles: [ViewingProfile]
    var onChosen: (ViewingProfile) -> Void

    @State private var showingAddProfile = false
    @State private var newProfileName = ""

    private var activeProfile: ViewingProfile? {
        ProfileStore.activeProfile(profiles: profiles)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // One horizontal row of profile cards, scrolling
                // sideways when there are more profiles than fit.
                // The "+" tile at the end of the row is the Add
                // profile affordance — same size as a profile
                // card. No list rows: it stays a picker.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(profiles) { profile in
                            ProfileCardView(
                                name: profile.name,
                                isActive: profile.id == activeProfile?.id
                            ) {
                                choose(profile)
                            }
                        }
                        Button {
                            showingAddProfile = true
                        } label: {
                            ProfileCardShell {
                                VStack(spacing: 10) {
                                    ZStack {
                                        Circle()
                                            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                            .frame(width: 56, height: 56)
                                        Image(systemName: "plus")
                                            .font(.title3)
                                    }
                                    .foregroundStyle(.secondary)
                                    Text("Add profile")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                }

                Text("Profiles share your playlists — a profile only remembers which sources are shown and which filters are on. Pick one to continue; you can switch profiles any time in Settings → Profile.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Who's watching?")
            .alert("Add profile", isPresented: $showingAddProfile) {
                TextField("Profile name", text: $newProfileName)
                Button("Add") { addProfile() }
                Button("Cancel", role: .cancel) { newProfileName = "" }
            } message: {
                Text("The new profile starts as a copy of the settings on screen now.")
            }
        }
    }

    private func choose(_ profile: ViewingProfile) {
        ProfileStore.switchProfile(to: profile, profiles: profiles, context: modelContext)
        onChosen(profile)
    }

    /// Same as Settings' Add profile: a new profile starting as a
    /// copy of the current settings, switched to at once — and
    /// that switch is the choice, so the gate records it.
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
        onChosen(profile)
    }
}

/// The shared card shape for the picker row: one fixed size for
/// profile cards and the "+" tile alike.
private struct ProfileCardShell<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .frame(width: 116, height: 148)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// One profile card: an initial mark in a circle, the name, and
/// — for the active profile — an accent ring plus a checkmark
/// badge, so the current profile is marked at a glance. Tapping
/// the card chooses the profile.
private struct ProfileCardView: View {
    let name: String
    let isActive: Bool
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ProfileCardShell {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(isActive ? 0.9 : 0.35))
                            .frame(width: 56, height: 56)
                        Text(String(name.prefix(1)).uppercased())
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Text(name)
                        .font(.subheadline.weight(isActive ? .semibold : .regular))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if isActive {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(10)
            }
            .overlay {
                if isActive {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

/// The brief loading screen between the picker and the app:
/// the chosen profile's name and a spinner, nothing else. It
/// shows for at most AppPreload.entryCap (see beginEntry /
/// waitForEntry) and is not cancellable — it blocks on nothing
/// but the local preload, and the cap guarantees entry.
struct ProfileLoadingView: View {
    let profileName: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(profileName)
                .font(.headline)
            Text("Loading your guide…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

#Preview {
    ProfileGateView()
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self, ViewingProfile.self], inMemory: true)
}

#endif // os(iOS)
