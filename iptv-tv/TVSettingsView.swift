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
        NavigationStack {
            List {
                TVSettingsAreaRow(area: .sources, subtitle: sourcesStatus) {
                    TVSourcesView(container: container)
                }
                TVSettingsAreaRow(area: .profile,
                                  subtitle: SettingsStatusLogicV2.profileSubtitle(
                                      activeName: activeProfile?.name,
                                      profileCount: profiles.count)) {
                    TVSettingsProfileView(container: container)
                }
                TVSettingsAreaRow(area: .playback,
                                  subtitle: SettingsStatusLogicV2.playbackSubtitle(
                                      proxyEntries: proxyEntryCount)) {
                    TVSettingsPlaybackView()
                }
                TVSettingsAreaRow(area: .data,
                                  subtitle: SettingsStatusLogicV2.dataSubtitle(
                                      iCloudAvailable: icloudSync.isICloudAvailable,
                                      tmdbKeySaved: tmdbKeySaved)) {
                    TVSettingsDataView(container: container)
                }
                TVSettingsAreaRow(area: .about, subtitle: RebuildInfo.versionLabel) {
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

/// One of the five sections, at ten feet: symbol, name,
/// status. The same symbols and names as the iPhone.
struct TVSettingsAreaRow<Destination: View>: View {
    let area: SettingsAreaV2
    let subtitle: String
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 28) {
                Image(systemName: area.systemImage)
                    .font(.title2)
                    .frame(width: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(area.title)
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

/// The TV's own minimal Add source form — Checkpoint 8's, moved
/// onto the v2 layer at M10: name + URL + type, validated the
/// same way the iPhone validates (M3UValidator, shared), saved
/// as a PlaylistV2 in the TV's own store, and loaded through
/// the Guide's runner. No sign-in here: a playlist that needs a
/// username / password has to be added on the iPhone app for
/// now (each device keeps its own store), and the form says so.
/// M11a moved it here from the Guide unchanged (the
/// Guide's empty state still opens it directly).
/// M11d left the form itself alone — typing a name and
/// an address IS the minimal add, and everything else
/// about a source is managed on its detail screen once
/// it exists; the faster path for many sources is the
/// config import in Data. Sign-in entry is M11e.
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
                    Text("Playlists that need a username and password can't be typed in here yet. A config import can bring them in with their sign-ins — Settings → Data → Import config — and each device keeps its own sources.")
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
