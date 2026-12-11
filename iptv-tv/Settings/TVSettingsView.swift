// TVSettingsView.swift
//
// The Apple TV Settings tab — redesigned at M11d of
// the rebuild (docs/REBUILD.md B.7), Eric's Dec 10,
// 2026 call: Settings was "1 long disorganized list of
// options", and the TV tab M11a–c accreted (sources
// with a Remove button, read-only Archive rows,
// samples, an About paragraph) was becoming the same
// thing at ten feet. Both platforms now open to the
// same five sections — Sources / Profile / Playback /
// Data / About (SettingsOrganizationV2, which also
// holds the inventory that nothing was lost) — each
// row saying its status without drilling in, each
// section its own screen, sub-screens wherever a
// section would make the remote scroll past dozens of
// unrelated focusable rows (hidden rails, watch
// providers per category, one source's detail).
//
// This file is the root, the shared row shapes, and
// Add source. The screens live beside it:
// TVSourcesView (the source list, samples, not
// imported), TVSourceDetailViews (one playlist / one
// On Demand source), TVSettingsProfileView (who's
// watching and what shows), TVSettingsDataView
// (Playback, Data, About — config import, sync, TMDB).
//
// Standing rules, unchanged: no catalog @Query anywhere
// in iptv-tv/ (counts come from the services at load
// boundaries and are held in state), source switches
// write through ProfileStoreV2 so every tab reads one
// truth, and a filter is applied only once the TV has
// a control for it — M11d is where those controls
// arrive, so country, only-guide-data and the film
// toggles start applying in this slice, through the one
// logic place each.
//
// Focus: plain Lists of navigation rows, toggles and
// buttons. Up/down walks a screen, Select drills in,
// Menu comes back — PROVIDED the pushed screen holds
// focus. Eric's Dec 10 screenshot proved the exception:
// Sample sources with every sample Loaded had zero
// focusable rows, focus fell back to the tab bar, and
// Menu at the tab bar exits to the tvOS Home Screen
// instead of popping. The law since: every pushed TV
// screen has a focusable element in EVERY state —
// loaded rows are links, and a screen of plain words
// (VPN, an empty log, no providers yet) carries them
// in TVInfoRow. Only a true tab root may exit.
//
// Dec 11, 2026: the TV root is seven categories by job
// -- Sources / Profiles / Guide & On Demand / Playback /
// Data / Diagnostics / About (Eric: "confusingly
// organized and hard to use"). Stacked lists kept over a
// split view, whose focus cannot be made correct blind.
// The iPhone keeps the shared five for now; the settings
// themselves, their stores and gates are unchanged.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVSettingsView: View {
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @StateObject private var icloudSync = ICloudSettingsSync.shared

    /// The TV store, for the services every screen builds.
    let container: ModelContainer

    @State private var proxyEntryCount = 0
    /// TMDB key PRESENCE, re-read when this screen's
    /// task runs — never any part of the key.
    @State private var tmdbKeySaved = KeychainHelper.tmdbAPIKey != nil
    @AppStorage(AppSettingsKey.bufferMode) private var bufferMode: String = "auto"
    @AppStorage(AppSettingsKey.decodeMode) private var decodeMode: String = "auto"

    /// Playback's current values, so the root answers
    /// "what is it set to" without drilling in.
    private var playbackStatus: String {
        let buffer = bufferMode == "auto" ? "Buffer auto" : "Buffer \(bufferMode) seconds"
        return buffer + " · VLC decoding \(decodeMode)"
    }

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var sourcesStatus: String {
        let onPlaylists = playlists.filter {
            ProfileStoreV2.isPlaylistEnabled($0, profile: activeProfile)
        }
        let onArchive = archiveSources.filter {
            ProfileStoreV2.isSourceEnabled($0, profile: activeProfile)
        }
        return SettingsStatusLogicV2.sourcesSubtitle(
            total: playlists.count + archiveSources.count,
            on: onPlaylists.count + onArchive.count,
            failed: onPlaylists.filter { $0.lastFetchError != nil }.count
                + onArchive.filter { $0.lastFetchError != nil }.count,
            notLoaded: onPlaylists.filter { $0.lastFetchedAt == nil }.count
                + onArchive.filter { $0.lastFetchedAt == nil }.count)
    }

    var body: some View {
        // Whole tab behind the parent PIN in a kids
        // profile (ParentGatedSettingsV2, Dec 11, 2026).
        ParentGatedSettingsV2 { settingsList }
    }

    private var settingsList: some View {
        NavigationStack {
            List {
                // Seven categories by job, not by which run
                // added what (Eric, Dec 11, 2026). Stacked
                // lists, not a split view: this is the focus
                // shape already proven on his TV.
                TVSettingsRootRow(
                    title: "Sources",
                    systemImage: "antenna.radiowaves.left.and.right",
                    subtitle: sourcesStatus) {
                    TVSourcesView(container: container)
                }
                TVSettingsRootRow(
                    title: "Profiles",
                    systemImage: "person.crop.circle",
                    subtitle: SettingsStatusLogicV2.profileSubtitle(
                        activeName: activeProfile?.name,
                        profileCount: profiles.count)) {
                    TVSettingsProfileView()
                }
                TVSettingsRootRow(
                    title: "Guide & On Demand",
                    systemImage: "list.bullet.rectangle",
                    subtitle: "Filters and rails for \(activeProfile?.name ?? "the active profile")") {
                    TVGuideOnDemandSettingsView(container: container)
                }
                TVSettingsRootRow(
                    title: "Playback",
                    systemImage: "play.rectangle",
                    subtitle: playbackStatus) {
                    TVSettingsPlaybackView()
                }
                TVSettingsRootRow(
                    title: "Data",
                    systemImage: "externaldrive",
                    subtitle: SettingsStatusLogicV2.dataSubtitle(
                        iCloudAvailable: icloudSync.isICloudAvailable,
                        tmdbKeySaved: tmdbKeySaved) + " · History") {
                    TVSettingsDataView(container: container)
                }
                TVSettingsRootRow(
                    title: "Diagnostics",
                    systemImage: "stethoscope",
                    subtitle: proxyEntryCount == 0
                        ? "VPN, last playback, proxy log"
                        : "VPN, last playback, proxy log (\(proxyEntryCount) requests)") {
                    TVSettingsDiagnosticsView()
                }
                TVSettingsRootRow(
                    title: "About",
                    systemImage: "info.circle",
                    subtitle: RebuildInfo.versionLabel) {
                    TVSettingsAboutView()
                }
            }
            .navigationTitle("Settings")
            .task {
                proxyEntryCount = ProxyLog.shared.snapshot().count
                tmdbKeySaved = KeychainHelper.tmdbAPIKey != nil
            }
            .onAppear {
                // Coming back from Data after saving a key
                // (or from Playback after a load) must not
                // leave the root saying the old thing.
                proxyEntryCount = ProxyLog.shared.snapshot().count
                tmdbKeySaved = KeychainHelper.tmdbAPIKey != nil
            }
        }
    }
}

// MARK: - Shared row shapes

/// One root category, at ten feet: symbol, name, and
/// its current status, so the root itself answers most
/// "what is it set to" checks. The TV's seven categories
/// are its own (Dec 11, 2026); the iPhone keeps the
/// shared five for now, same settings either way.
struct TVSettingsRootRow<Destination: View>: View {
    let title: String
    let systemImage: String
    let subtitle: String
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 28) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .frame(width: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title3)
                        .bold()
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 10)
        }
    }
}

/// A sub-screen row: name, what is in it, chevron.
struct TVSettingsSubRow<Destination: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title3)
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 6)
        }
    }
}

/// A label/value line that is a focus stop, so a screen
/// of facts (a source's address, the About screen) can
/// be scrolled with the remote. Select does nothing:
/// the line is the record.
struct TVSettingsFactRow: View {
    let label: String
    let value: String
    var monospaced = false

    var body: some View {
        Button {
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(monospaced ? .callout.monospaced() : .title3)
                    .multilineTextAlignment(.leading)
            }
            .padding(.vertical, 4)
        }
    }
}

/// Plain words as a focus stop (see the file header's
/// focus law): a pushed screen whose only content is
/// text must still hold focus, or Menu exits the app
/// from the tab bar instead of popping. Select does
/// nothing; the words are the record.
struct TVInfoRow: View {
    let text: String

    var body: some View {
        Button {
        } label: {
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .padding(.vertical, 4)
        }
    }
}

// MARK: - Add source

/// The TV's Add source form — Checkpoint 8's, moved
/// onto the v2 layer at M10, given sign-in at M11e:
/// name + URL + type + the same optional sign-in the
/// iPhone sheet has, validated the same way
/// (M3UValidator, shared) WITH the typed credentials,
/// saved as a PlaylistV2 in the TV's own store, and
/// loaded through the Guide's runner. Sign-in had to
/// land here and not only on the detail screen: a
/// bare Xtream server address cannot become a get.php
/// URL, and an authenticated playlist answers 401,
/// until the credentials exist — validation before
/// save would refuse exactly the sources sign-in is
/// for. The rules are PlaylistSignInLogicV2's, shared:
/// a query-credentialed Xtream address needs no
/// separate sign-in, a kind with no secret is refused
/// before the network, and the secret reaches the
/// Keychain only after validation succeeds, so a
/// wrong password is never stored. A config import
/// (Settings → Data) is still the fast path for many
/// sources; this is the one-source path, complete.
struct TVAddSourceView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var runner: GuideLoadRunner

    @State private var name = ""
    @State private var urlText = ""
    @State private var kind: PlaylistKind = .live
    @State private var vpnOnly = false
    @State private var authKind: PlaylistAuthKind = .none
    @State private var authUsername = ""
    @State private var authSecret = ""
    @State private var isValidating = false
    /// The check in flight, held so it can be stopped
    /// (Dec 11, 2026 freeze fix): Cancel below, or
    /// leaving the form, cancels the download and scan -
    /// a source is never added behind the user's back
    /// minutes after they walked away.
    @State private var validationTask: Task<Void, Never>?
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
                if PlaylistSignInLogicV2.addressCarriesCredentials(urlText) {
                    Section {
                        Text("This Xtream address already carries its username and password — a separate sign-in below is not needed and will be ignored.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if let bareURL = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
                   XtreamURL.isBareServer(bareURL) {
                    Section {
                        Text(authKind == .basic
                             ? "This is an Xtream server address, not a playlist — with the username and password below, the app will fetch get.php from this server. No get.php needed in the address."
                             : "This is an Xtream server address, not a playlist — a username and password are needed. Pick Username + password below and the app will fetch get.php from this server with them.")
                            .font(.callout)
                            .foregroundStyle(authKind == .basic ? Color.secondary : Color.red)
                    }
                }
                Section {
                    Picker("Sign-in", selection: $authKind) {
                        ForEach(PlaylistAuthKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    if authKind == .basic {
                        TextField("Username", text: $authUsername)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $authSecret)
                            .textContentType(.password)
                    } else if authKind == .bearer {
                        SecureField("Token (or a full “Scheme value” header)",
                                    text: $authSecret)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Sign-in (optional)")
                } footer: {
                    Text("Only for playlists that ask. The password or token is saved in the Keychain on this Apple TV, after the address checks out — never in the playlist, never shown again, never synced. When the keyboard is up, your iPhone can type for this TV.")
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
                if let successText {
                    Section { Text(successText).foregroundStyle(.green) }
                }
                Section {
                    Button(isValidating ? "Checking the playlist…" : "Add source") {
                        addSource()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                              || urlText.trimmingCharacters(in: .whitespaces).isEmpty
                              || isValidating)
                    if isValidating {
                        // The check downloads the playlist
                        // once to prove it is one; on a big
                        // panel that is a real wait, and it
                        // is the user's to stop. Focusable,
                        // so the remote is never trapped on
                        // a disabled button.
                        Button("Cancel the check") {
                            validationTask?.cancel()
                        }
                    }
                }
            }
            .navigationTitle("Add source")
        }
        .onDisappear { validationTask?.cancel() }
    }

    private func addSource() {
        guard !isValidating else { return }
        isValidating = true
        errorText = nil
        successText = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The shared sign-in rules, decided before the
        // network: a refusal here (a kind with no secret
        // typed) never fetches, and the decision builds
        // the header validation runs with.
        let decision: PlaylistSignInLogicV2.Decision
        switch PlaylistSignInLogicV2.addOutcome(
            urlString: trimmedURL, kind: authKind,
            username: authUsername, typedSecret: authSecret) {
        case .refuse(let message):
            isValidating = false
            errorText = message
            return
        case .save(let decided):
            decision = decided
        }
        let authorization = PlaylistSignInLogicV2.authorizationHeader(
            for: decision)
        // The same validation the iPhone applies: a parseable
        // http(s) URL that really does point at an M3U playlist.
        // The file is fetched and checked here, so a typo'd URL
        // is reported in the form instead of landing as a dead
        // source (the runner would only stamp the row). The
        // check itself is off the main actor and chunked
        // (M3UValidator, Dec 11, 2026): this task only
        // awaits it, so the form and the remote stay live.
        validationTask = Task {
            let entries: Int
            do {
                entries = try await M3UValidator.validate(
                    urlString: trimmedURL, authorization: authorization)
            } catch is CancellationError {
                isValidating = false
                return
            } catch let error as PlaylistValidationError {
                isValidating = false
                errorText = error.errorDescription ?? "That playlist could not be loaded."
                return
            } catch {
                isValidating = false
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
                authKind: decision.kind,
                authUsername: decision.username,
                vpnOnly: vpnOnly
            )
            // On for the profile adding it, nobody else
            // (SourceEnablementV2, Dec 11, 2026).
            playlist.addedByProfileId = SourceEnablementV2.currentProfileId()
            modelContext.insert(playlist)
            do {
                try modelContext.save()
            } catch {
                isValidating = false
                errorText = "The source could not be saved: \(error.localizedDescription)"
                return
            }
            // Only now, after validation succeeded: the
            // secret to the Keychain, kind + username
            // already on the row.
            PlaylistSignInLogicV2.apply(decision, to: playlist)
            authSecret = ""
            ICloudSettingsSync.shared.pushSoon()
            // Load it through the runner (its job outlives
            // this form): a live source's channels appear in
            // the Guide behind this sheet, a VOD source's
            // films in On Demand (M11c) — an explicit add
            // loads immediately, unlike a missing source
            // found at launch.
            runner.startLoad(for: [playlist], guideIsEmpty: false)
            isValidating = false
            successText = "Added “\(trimmedName)” — \(entries.formatted()) entries. It is loading — close this form to watch it land."
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            dismiss()
        }
    }
}

#endif // os(tvOS)
