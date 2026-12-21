// TVSettingsDataView.swift
//
// Settings → Playback, Data and About on the Apple TV —
// M11d of the rebuild (docs/REBUILD.md B.7).
//
// Data is where this TV gets set up. Typing a dozen
// playlist addresses with a remote is not a setup path,
// tvOS has no Files app and no paste. Source
// definitions now sync through the shared iCloud store
// (SetupSyncV2, later in M11d), so config import from
// a typed address is the backup / by-hand mechanism —
// and the only path that can carry a sign-in:
// ConfigURLImportV2 fetches the same version-2
// playlists.json the iPhone file picker reads, through
// the same decode and the same secret rules (sign-ins
// to the Keychain, never onto a row; the address never
// logged or stored). The screen is built around the
// remote: one field, the scheme filled in for you,
// what to serve and how, and an honest answer either
// way. After an import the new sources load from
// Sources — deliberately not automatically here, so a
// 100k-entry panel never starts downloading because a
// config landed.
//
// Export is absent on TV, on purpose: there is no
// Files app, no share sheet and no clipboard to export
// TO, and a screen showing JSON at ten feet would be
// theatre. The iPhone exports; this TV imports.
//
// The TMDB key lives in the Keychain under the same
// helper as the iPhone, entered in a secure field,
// shown only as saved / not saved — never any part of
// the value, here or in a log.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

// MARK: - Playback

struct TVSettingsPlaybackView: View {
    var body: some View {
        List {
            Section("Player") {
                Text("The player is chosen automatically for each stream: the native player where it can play the format, VLC where it cannot, through the local proxy on this device either way. Buffering and VLC decoding below are the choices. When a stream fails, Settings → Diagnostics has the full record and the proxy log.")
                    .foregroundStyle(.secondary)
            }
            QualitySettingsSectionV2()
            BufferSettingsSectionV2()
            DecodingSettingsSectionV2()
            WeakStreamSettingsSectionV2()
        }
        .navigationTitle("Playback")
    }
}

/// Diagnostics on its own root screen (Dec 11, 2026):
/// reachable in one move when a stream just failed, never
/// in the way of the two playback choices. Same screens,
/// same records -- only the door moved.
struct TVSettingsDiagnosticsView: View {
    @State private var proxyEntryCount = 0

    var body: some View {
        List {
            Section {
                TVSettingsSubRow(
                    title: "Last playback",
                    subtitle: "The full record of the last attempt; also on your iPhone under Settings, Data, From Apple TV") {
                    LastDiagnosticsViewV2()
                }
                TVSettingsSubRow(
                    title: "Proxy log",
                    subtitle: proxyEntryCount == 0
                        ? "No requests yet this session"
                        : "The last \(proxyEntryCount) requests the local proxy made") {
                    ProxyLogViewV2()
                }
                TVSettingsSubRow(
                    title: "VPN",
                    subtitle: VpnClassificationV2.statusLine(VpnMonitor.shared.vpnState)) {
                    TVVpnStatusView()
                }
            } footer: {
                #if DEBUG
                Text("Debug build - playback and load times are not representative. A Release build is the biggest single speed lever on this TV.")
                #endif
                Text("A failed stream's own Details has the same record on the spot. Background jobs and series grouping report in Settings → Data, with the library they work on.")
            }
        }
        .navigationTitle("Diagnostics")
        .onAppear { proxyEntryCount = ProxyLog.shared.snapshot().count }
    }
}

// MARK: - Data

struct TVSettingsDataView: View {
    let container: ModelContainer
    @StateObject private var icloudSync = ICloudSettingsSync.shared
    @State private var storageBytes: Int64?
    @State private var tmdbKeySaved = KeychainHelper.tmdbAPIKey != nil
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse)
    private var allRecentlyWatched: [RecentlyWatchedV2]
    @Query(sort: \ResumePositionV2.updatedAt, order: .reverse)
    private var allResumeRows: [ResumePositionV2]

    /// This profile's history at a glance. History lives
    /// in Data at Eric's explicit call (Dec 11, 2026:
    /// "the recently viewed stuff I think should be in
    /// data"); the clears stay confirmed, on the history
    /// screen itself, never beside an everyday toggle.
    private var historyStatus: String {
        let channels = allRecentlyWatched
            .filter { $0.profileId == HistoryProfileV2.currentId() }.count
        let titles = allResumeRows
            .filter { $0.profileId == HistoryProfileV2.currentId() }.count
        if channels == 0, titles == 0 { return "Nothing watched yet" }
        return "\(channels) channel\(channels == 1 ? "" : "s") · \(titles) title\(titles == 1 ? "" : "s") in Continue Watching"
    }

    var body: some View {
        List {
            Section {
                TVSettingsSubRow(
                    title: "Recently Watched & Continue Watching",
                    subtitle: historyStatus) {
                    TVRecentlyWatchedView()
                }
            } header: {
                Text("History")
            } footer: {
                Text("This profile's history only: remove one entry, or clear a list, inside. Favorites and your library are not touched.")
            }
            Section("Sync & setup") {
                TVSettingsSubRow(
                    title: "iCloud sync",
                    subtitle: icloudSync.isICloudAvailable
                        ? "Available" : "Not available") {
                    TVICloudSyncView()
                }
            }
            Section("Config") {
                TVSettingsSubRow(
                    title: "Import config",
                    subtitle: "Every playlist and source from one address") {
                    TVConfigImportView(container: container)
                }
                Text("Export lives on the iPhone — this TV has no Files app, share sheet or clipboard to export to. Export there, import here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Services") {
                TVSettingsSubRow(
                    title: "TMDB",
                    subtitle: tmdbKeySaved ? "API key saved" : "No API key saved") {
                    TVTmdbSettingsView(container: container)
                }
            }
            SeriesGroupingSettingsSectionV2(container: container)
            Section("Storage") {
                TVSettingsFactRow(
                    label: "Library on this device",
                    value: SettingsStatusLogicV2.storageText(bytes: storageBytes))
                Text("Channels, films, guide data, favorites and resume positions, in this TV's own store. Playlists are re-fetched from their hosts; nothing here is uploaded anywhere.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Data")
        .task {
            if let url = container.configurations.first?.url {
                storageBytes = SettingsStorageV2.storeBytes(at: url)
            }
        }
        .onAppear { tmdbKeySaved = KeychainHelper.tmdbAPIKey != nil }
    }
}

/// Config import from a typed address — the TV's setup
/// path, given a whole screen and plain instructions
/// rather than a field buried in a list.
struct TVConfigImportView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]

    let container: ModelContainer
    @State private var address = ""
    @State private var isImporting = false
    @State private var message: String?
    @State private var messageIsError = false

    var body: some View {
        List {
            Section {
                TextField("192.168.1.20:8000/playlists.json", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(isImporting ? "Importing…" : "Import from this address") {
                    Task { await importNow() }
                }
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty
                          || isImporting)
                if let message {
                    Text(message)
                        .foregroundStyle(messageIsError ? Color.red : Color.secondary)
                }
            } header: {
                Text("Address of playlists.json")
            } footer: {
                Text("The scheme can be left off: a home-network address is read as http, anything else as https. The address is used once and never stored or logged.")
            }
            Section("How to serve it") {
                Text("On a computer on the same network, in the folder holding playlists.json:")
                    .foregroundStyle(.secondary)
                TVSettingsFactRow(label: "Command",
                                  value: "python3 -m http.server 8000",
                                  monospaced: true)
                Text("Then type that computer's address here, like 192.168.1.20:8000/playlists.json. Export the file first in the iPhone app under Settings → Data, or use config/playlists.json from the web app repo. Sources already on this TV are skipped, never duplicated or overwritten; On Demand sources are updated in place without touching their switches or load state.")
                    .foregroundStyle(.secondary)
            }
            Section("Sign-ins") {
                Text("A config can carry playlist sign-ins. They move straight to this TV's Keychain on import and are never stored with a playlist, shown, or synced. But the file itself is plain text, and a plain http address can be read by anyone on the network — serve it briefly, stop the server when the import lands, and delete the file. An export from the iPhone never contains sign-ins at all, so those playlists arrive needing one.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Import config")
    }

    private func importNow() async {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            let url = try ConfigURLImportV2.validatedURL(address)
            let data = try await ConfigURLImportV2.fetchData(from: url)
            let config = try ConfigURLImportV2.decode(data)
            let summary = ConfigImportV2.importConfig(
                config,
                existingPlaylists: playlists,
                existingSources: archiveSources,
                context: modelContext)
            messageIsError = false
            message = summary.message
                + " Nothing has downloaded yet — open Settings → Sources and load what you want, one source at a time or Load missing titles."
            address = ""
            ICloudSettingsSync.shared.pushSoon()
        } catch {
            messageIsError = true
            message = error.localizedDescription
        }
    }
}

struct TVICloudSyncView: View {
    @StateObject private var icloudSync = ICloudSettingsSync.shared

    var body: some View {
        List {
            Section {
                TVSettingsFactRow(
                    label: "iCloud sync",
                    value: icloudSync.status.label)
                Text(ICloudSyncCopyV2.whatSyncs)
                    .foregroundStyle(.secondary)
                Text(ICloudSyncCopyV2.whatNever)
                    .foregroundStyle(.secondary)
                if !icloudSync.isICloudAvailable {
                    Text(ICloudSyncCopyV2.unavailable)
                        .foregroundStyle(.secondary)
                }
                Text(ICloudSyncCopyV2.appleOnly)
                    .foregroundStyle(.secondary)
                Button {
                    Task { await icloudSync.syncNow() }
                } label: {
                    if icloudSync.isSyncing {
                        HStack { ProgressView(); Text("Syncing...") }
                    } else {
                        Text("Sync now")
                    }
                }
                .disabled(icloudSync.isSyncing)
                Text(KvsStatusV2.usageLine(bytes: icloudSync.statusFacts.usageBytes))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let received = icloudSync.statusFacts.lastExternalChangeAt {
                    Text("Settings last received from another device \(received.formatted(date: .abbreviated, time: .standard)).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let last = icloudSync.lastSyncAt {
                    Text("Last synced \(last.formatted(date: .abbreviated, time: .standard)).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let note = icloudSync.lastSyncNote {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let push = icloudSync.lastPushAt {
                    Text("Last sent to iCloud \(push.formatted(date: .abbreviated, time: .standard)).")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let pull = icloudSync.lastPullAt {
                    Text("Last checked iCloud \(pull.formatted(date: .abbreviated, time: .standard)).")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let detail = icloudSync.syncDetail {
                    Text(detail)
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let gate = icloudSync.gateSyncNote {
                    Text(gate)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("iCloud sync")
        .task { icloudSync.refreshAvailability() }
    }
}

/// The TMDB key and cache. The key is a secure field,
/// verified with TMDB after saving exactly as on
/// iPhone, and its value is never shown in any part.
struct TVTmdbSettingsView: View {
    let container: ModelContainer
    @State private var keyInput = ""
    @State private var keySaved = KeychainHelper.tmdbAPIKey != nil
    @State private var status: String?
    @State private var statusIsError = false
    @State private var isVerifying = false
    @State private var cacheStats: TmdbCacheStatsV2?

    private var tmdb: TmdbServiceV2 { TmdbServiceV2(container: container) }

    var body: some View {
        List {
            Section {
                TVSettingsFactRow(label: "TMDB API key",
                                  value: keySaved ? "Saved" : "Not saved")
                SecureField("TMDB API key", text: $keyInput)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button(isVerifying ? "Checking key with TMDB…" : "Save key") {
                    saveKey()
                }
                .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || isVerifying)
                if let status {
                    Text(status)
                        .foregroundStyle(statusIsError ? Color.red : Color.green)
                }
                if keySaved {
                    Button("Remove key", role: .destructive) {
                        KeychainHelper.tmdbAPIKey = nil
                        keySaved = false
                        status = nil
                    }
                }
            } header: {
                Text("API key")
            } footer: {
                Text("Film details, cast and Where to watch need a free key from themoviedb.org → Settings → API. Typing it with the remote is a chore and there is no paste on this TV — the iPhone's key cannot sync here, on purpose: keys stay in the Keychain of the device that entered them, and no part of the key is ever shown or logged.")
            }
            Section {
                if let stats = cacheStats {
                    Text(stats.count == 0
                         ? "The TMDB cache is empty."
                         : "\(stats.count) cached TMDB \(stats.count == 1 ? "entry" : "entries").")
                        .foregroundStyle(.secondary)
                }
                Button("Clear TMDB cache", role: .destructive) {
                    Task {
                        _ = await tmdb.clearCache()
                        cacheStats = await tmdb.cacheStats()
                    }
                }
                .disabled(cacheStats?.count == 0)
            } header: {
                Text("Cache")
            } footer: {
                Text("Deletes the saved TMDB details, Where to watch, recommendations and provider list. The next time a film is opened the app fetches them again. The key, favorites, playlists and resume positions are not touched.")
            }
        }
        .navigationTitle("TMDB")
        .task { cacheStats = await tmdb.cacheStats() }
    }

    private func saveKey() {
        KeychainHelper.tmdbAPIKey =
            keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        keySaved = KeychainHelper.tmdbAPIKey != nil
        keyInput = ""
        isVerifying = true
        status = nil
        let tmdb = tmdb
        Task {
            let error = await tmdb.checkKey()
            isVerifying = false
            if let error {
                statusIsError = true
                status = error.localizedDescription
            } else {
                statusIsError = false
                status = "TMDB accepted this key."
            }
        }
    }
}

// MARK: - About

struct TVSettingsAboutView: View {
    var body: some View {
        List {
            Section {
                TVSettingsFactRow(label: "Version", value: RebuildInfo.versionLabel)
            }
            Section("What changed") {
                EmptyView()
            }
            WhatsNewSectionsV2()
            Section {
                Text("A private TV guide and player. It ships with no channels or films — you add your own playlists. Your setup syncs between your devices through iCloud; catalogs and passwords stay on each device.")
                    .foregroundStyle(.secondary)
                Text("Sources, profiles, settings, favorites and resume positions sync with the iPhone through iCloud; passwords and the downloaded library stay per device. Diagnostics has its own screen in Settings: the last playback record, the proxy log, and VPN status.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("About")
    }
}

#endif // os(tvOS)


/// VPN status on the TV (Dec 10, 2026): real interface
/// detection now, honest states, Check again always
/// focusable. Detection only; names stay on device.
struct TVVpnStatusView: View {
    @ObservedObject private var vpn = VpnMonitor.shared
    var body: some View {
        List {
            Section("Status") {
                TVInfoRow(text: VpnClassificationV2.statusLine(vpn.vpnState))
                if let checked = vpn.lastChecked {
                    TVInfoRow(text: "Last checked \(checked.formatted(date: .omitted, time: .standard)) · \(vpn.pathSummary)")
                }
                Button(vpn.isChecking ? "Checking…" : "Check again") {
                    vpn.refresh()
                }
            }
            Section("Tunnel interfaces") {
                if vpn.interfaceDetails.isEmpty {
                    TVInfoRow(text: "None seen. A tvOS VPN app that is connected should bring one up; if yours is on and this stays empty, tvOS is hiding it from apps and VPN-only sources will stay locked here.")
                } else {
                    ForEach(vpn.interfaceDetails) { detail in
                        TVInfoRow(text: "\(detail.name) · \(detail.classification.label) · \(detail.classificationReason)")
                    }
                }
            }
            Section {
                TVInfoRow(text: "A tunnel with its own IPv4 address counts as a VPN and unlocks VPN-only sources. A tunnel without one cannot be called either way from inside an app on tvOS - this screen says so rather than guessing. The VPN-only flag syncs with the source through iCloud.")
            }
        }
        .navigationTitle("VPN")
        .onAppear { vpn.refresh() }
    }
}
