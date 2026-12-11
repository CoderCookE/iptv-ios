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
// ProfileStoreV2.switchProfile Settings uses), and the Add
// profile flow is unchanged.
//
// The picker doubles as the launch warm-up screen: while it is
// up, the gate warms the app preload for the active profile
// (see AppPreloadV2) — the Guide's first scan and page and
// On Demand's first film slice, all read from the local store.
//
// Tapping a profile shows a brief loading screen, which waits
// for the CHOSEN profile's preload — the picker's preload when
// he picks the active profile, a fresh one started at the tap
// when he picks a different profile — but only up to a hard cap
// (EntryWaitRaceV2, ~6 seconds; see waitForEntry in
// AppPreloadV2). When the cap expires first, the app enters
// anyway with whatever has landed; the views adopt what exists
// and finish the rest with their normal paths.
//
// Deliberately separate from ContentView: the tab shell keeps
// working exactly as before, and profile switching in Settings
// (ProfileStoreV2.switchProfile) is untouched — the picker just
// calls the same switch, then records the choice.
//
// M10 (entry cutover): the gate is v2-only. prepare() runs
// the one-time B.6 setup copy (SetupCopyService) FIRST —
// before the v2 Default profile is ensured and before the
// preload warms — because the copy carries the v1 profiles
// over with their original ids and the shared UserDefaults
// active-id already names the v1 active profile: ensuring a
// Default first would leave a duplicate Default beside the
// copied profiles. The copy is marker-guarded inside the
// service, so every later launch skips it in one defaults
// read. The demo seed runs after the copy for the same
// reason (a copied install is not an empty store), and is
// awaited before the warm so the preload's slug snapshot
// includes the samples on a fresh install.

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
    @AppStorage(AppSettingsKey.profileChosen) private var profileChosen = false
    /// The v2 store, handed down from the app. The gate
    /// runs the setup copy against it, ensures the v2
    /// Default profile on it, warms the v2 preload behind
    /// the picker, and hands it to ContentView on entry.
    var rebuildContainer: ModelContainer
    /// The v2 preload holder, created in prepare().
    @State private var preloadV2: AppPreloadV2?
    @State private var ready = false
    /// What prepare() is doing, when it is worth naming:
    /// a fresh install may spend a few seconds waiting
    /// for iCloud's profiles, and a bare spinner is how
    /// that reads as a hang.
    @State private var preparingLine = "Loading…"
    @State private var entered = false
    /// The profile Eric just tapped, while the loading screen
    /// waits for its preload (see beginEntry). Nil on the
    /// picker itself.
    @State private var enteringProfileName: String?
    @State private var showingPinPrompt = false
    @State private var pinEntry = ""
    @State private var pinWasWrong = false
    /// The same throttle every PIN door carries: three
    /// wrong tries, 30 seconds (Dec 11, 2026 - this alert
    /// was the one unthrottled door left).
    @State private var pinWrongAttempts = 0
    @State private var pinPausedUntil: Date?

    var body: some View {
        Group {
            if entered {
                ContentView(rebuildContainer: rebuildContainer, rebuildPreload: preloadV2)
            } else if let enteringProfileName {
                ProfileLoadingView(profileName: enteringProfileName) {
                    preloadV2?.completion.skipped = true
                }
                    .task {
                        await beginEntry()
                    }
            } else if ready {
                ProfilePickerViewV2 { profile in
                    profileChosen = true
                    enteringProfileName = profile.name
                }
                .modelContainer(rebuildContainer)
            } else {
                ProgressView { Text(preparingLine) }
            }
        }
        // A safe-area inset, not an overlay (Dec 10, 2026):
        // the timestamp stamp is long, and an overlay draws
        // it OVER the picker's footnote and the loading
        // text on short screens. Real layout: the content
        // ends where the stamp begins.
        .safeAreaInset(edge: .bottom, spacing: 0) {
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
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .task {
            await prepare()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .iptvSwitchProfileRequested)) { _ in
            // Log out (Dec 10, 2026): back to Who's watching.
            // Playback stops - the centre lives in
            // ContentView and goes with it, which is the
            // honest meaning of logging out mid-stream.
            // Stored data, resume and history are untouched;
            // a load in flight is not cancelled by this, but
            // its surfaces rebuild on re-entry and the
            // checkpoint resume covers a load that died with
            // its view. The preload holder stays: picking
            // the same profile re-enters on its warm state.
            // Leaving a kids profile asks for the parent
            // PIN when one is set (Dec 10, 2026).
            if UserDefaults.standard.string(
                forKey: AppSettingsKey.activeProfileKind)
                == ProfileKindV2.kids.rawValue,
                UserDefaults.standard.bool(forKey: AppSettingsKey.kidsRequirePinToSwitch),
                ParentPinV2.isSet {
                pinEntry = ""
                pinWasWrong = false
                showingPinPrompt = true
                return
            }
            entered = false
            enteringProfileName = nil
        }
        .alert("Parent PIN", isPresented: $showingPinPrompt) {
            SecureField("PIN", text: $pinEntry)
                .keyboardType(.numberPad)
            Button("Switch profile") {
                if let pinPausedUntil, pinPausedUntil > Date() {
                    pinWasWrong = true
                    showingPinPrompt = true
                } else if ParentPinV2.isSet, ParentPinV2.verify(pinEntry) {
                    pinWrongAttempts = 0
                    entered = false
                    enteringProfileName = nil
                } else {
                    pinWrongAttempts += 1
                    let pause = ProfilePinV2.pauseSeconds(
                        wrongAttempts: pinWrongAttempts)
                    if pause > 0 {
                        pinPausedUntil = Date().addingTimeInterval(Double(pause))
                        pinWrongAttempts = 0
                    }
                    pinWasWrong = true
                    showingPinPrompt = true
                }
                pinEntry = ""
            }
            Button("Cancel", role: .cancel) { pinEntry = "" }
        } message: {
            Text(pinWasWrong
                ? "That PIN was not right. Three wrong tries pause entry for 30 seconds."
                : "Leaving a kids profile needs the parent PIN.")
        }
    }

    /// The loading screen's wait: make sure the preload running
    /// is the CHOSEN profile's (the picker already switched to
    /// it, so the builder now reads it as active — starting is a
    /// no-op when the picker's preload was for this profile, and
    /// restarts it for the chosen one when it wasn't), wait for
    /// it up to the hard cap, then enter regardless of whether
    /// it landed, and run the B.3 post-entry sequence.
    @MainActor
    private func beginEntry() async {
        guard let preloadV2 else {
            // prepare() always creates the holder before
            // the picker can show; this is only the
            // defensive path — enter rather than hang.
            entered = true
            return
        }
        startV2Preload(preloadV2)
        await preloadV2.waitForEntry()
        ProfilePreloadLogV2.shared.noteLanding(owed: preloadV2.coreOwed)
        entered = true
        // Safe mode holds the whole post-entry stretch -
        // interrupted loads, stale guides, dedupe,
        // enrichment - for the banner's Resume.
        LaunchSafetyCenterV2.shared.runOrDefer {
            Task {
                await preloadV2.runPostEntrySequence()
            }
        }
    }

    /// Prepare the launch, once, in order:
    ///   1. the one-time setup copy (B.6) — marker-guarded
    ///      in the service, a no-op after the first launch;
    ///   2. the v2 Default profile ensured, so the picker
    ///      always has at least one row and the preload
    ///      builders can read the active profile;
    ///   3. the demo seed on a completely empty store;
    ///   4. iCloud sync started HERE, with a bounded wait
    ///      for synced profiles on a seed-only device
    ///      (Dec 11, 2026 - sync used to start in
    ///      ContentView, after the pick, so a fresh
    ///      install's gate could only ever offer Default);
    ///   5. the v2 preload warm behind the picker, for
    ///      whichever profile sync settled on.
    /// The picker shows only when all five have landed
    /// (`ready`), so nothing the picker or the preload
    /// reads can race the copy. The copy is dozens of
    /// setup rows read from a local file — bounded, and
    /// the gate already showed a spinner until ready.
    @MainActor
    private func prepare() async {
        guard !ready else { return }
        _ = await SetupCopyService(container: rebuildContainer).copyIfNeeded()
        ProfileStoreV2.ensureDefaultProfile(context: ModelContext(rebuildContainer))
        // History migration is small and idempotent, but
        // in safe mode even small launch writes wait for
        // Resume (LaunchSafetyV2) - opens first.
        LaunchSafetyCenterV2.shared.runOrDefer {
            WatchHistoryV2.migrateSharedHistory(context: ModelContext(rebuildContainer))
            FavoritesProfileV2.migrateSharedFavorites(context: ModelContext(rebuildContainer))
            KeychainHelper.migrateSecretsToICloud(playlistSlugs:
                ((try? ModelContext(rebuildContainer).fetch(FetchDescriptor<PlaylistV2>())) ?? []).map(\.slug))
        }
        // The demo seed (Dec 9, 2026 decision,
        // docs/REBUILD.md): two sample sources on a
        // completely empty v2 store, so a fresh install
        // has something to test with. Awaited — unlike
        // the pre-M10 fire-and-forget task, whose race
        // with the preload's slug snapshot could leave
        // the samples out of the first warm entirely.
        _ = await SampleSeedService(container: rebuildContainer).seedIfEmpty()
        // Series grouping (Dec 10, 2026): background,
        // resumable, never a gate on entry. First launch
        // with a catalog stamps it page by page while TV
        // stays episodes; the flip is whole.
        LaunchSafetyCenterV2.shared.runOrDefer {
            SeriesGroupingCenterV2.shared.start(container: rebuildContainer)
        }
        preparingLine = "Checking iCloud for your profiles…"
        await ICloudSettingsSync.shared.startForProfileGate(
            context: ModelContext(rebuildContainer))
        let holder = AppPreloadV2(container: rebuildContainer)
        preloadV2 = holder
        startV2Preload(holder)
        ready = true
    }

    /// (Re)start the v2 preload for the currently active
    /// profile: the builders read the v2 store through a
    /// fresh context, and AppPreloadV2.start is a no-op
    /// when the running warm is already for these
    /// signatures.
    @MainActor
    private func startV2Preload(_ holder: AppPreloadV2) {
        let context = ModelContext(rebuildContainer)
        guard let built = V2PreloadBuilder.guideFilter(context: context) else { return }
        holder.start(
            guideFilter: built.filter, signature: built.signature,
            filmFilter: V2PreloadBuilder.filmFilter(context: context),
            profileName: enteringProfileName ?? "your profile")
    }
}

/// The brief loading screen between the picker and the app:
/// the chosen profile's name and a spinner, nothing else. It
/// shows for at most the entry cap (see beginEntry /
/// waitForEntry) and is not cancellable — it blocks on nothing
/// but the local preload, and the cap guarantees entry.
struct ProfileLoadingView: View {
    let profileName: String
    var onStartNow: () -> Void = {}
    @ObservedObject private var preloadLog = ProfilePreloadLogV2.shared

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(profileName)
                .font(.headline)
            // The step it is actually on (Dec 10, 2026):
            // favorites and categories, guide data, On
            // Demand - never a spinner with a slogan.
            Text(preloadLog.currentLine ?? "Loading your guide…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Button("Start now") { onStartNow() }
                .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview {
    ProfileGateView(rebuildContainer: try! RebuildSchema.makeContainer(inMemory: true))
}

#endif // os(iOS)
