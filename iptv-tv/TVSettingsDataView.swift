// TVSettingsDataView.swift
//
// Settings → Playback, Data and About on the Apple TV —
// M11d of the rebuild (docs/REBUILD.md B.7).
//
// Data is where this TV gets set up. Typing a dozen
// playlist addresses with a remote is not a setup path,
// tvOS has no Files app and no paste, and the two
// targets cannot see each other's iCloud key-value
// store (different bundle ids, per-app store ids — the
// M11d record has the evidence), so config import from
// a typed address is the first-class mechanism:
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
    @State private var proxyEntryCount = 0

    var body: some View {
        List {
            Section("Player") {
                Text("The player is chosen automatically for each stream: the native player where it can play the format, VLC where it cannot, through the local proxy on this device either way. There is nothing to set — a stream that fails says what the host answered, and the proxy log below has the requests.")
                    .foregroundStyle(.secondary)
            }
            Section("Diagnostics") {
                TVSettingsSubRow(
                    title: "VPN",
                    subtitle: "Not detectable on Apple TV") {
                    List {
                        Section {
                            Text("tvOS has no API that reports whether a VPN is connected, and this Apple TV has no VPN of its own to detect. A source marked VPN-only therefore stays locked here — the row and the Guide say so instead of failing silently in the player.")
                                .foregroundStyle(.secondary)
                            Text("The VPN-only flag itself is still yours to set on a source's detail screen, where detection works and the full readout lives in Settings → Playback → VPN. The flag does not sync between the devices — separate iCloud stores — so each is set on its own.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("VPN")
                }
                TVSettingsSubRow(
                    title: "Proxy log",
                    subtitle: proxyEntryCount == 0
                        ? "No requests yet this session"
                        : "The last \(proxyEntryCount) requests the local proxy made") {
                    ProxyLogViewV2()
                }
            }
        }
        .navigationTitle("Playback")
        .onAppear { proxyEntryCount = ProxyLog.shared.snapshot().count }
    }
}

// MARK: - Data

struct TVSettingsDataView: View {
    let container: ModelContainer
    @StateObject private var icloudSync = ICloudSettingsSync.shared
    @State private var storageBytes: Int64?
    @State private var tmdbKeySaved = KeychainHelper.tmdbAPIKey != nil

    var body: some View {
        List {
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
            Section {
                TVSettingsSubRow(
                    title: "iCloud sync",
                    subtitle: icloudSync.isICloudAvailable
                        ? "Available" : "Not available") {
                    TVICloudSyncView()
                }
                TVSettingsSubRow(
                    title: "TMDB",
                    subtitle: tmdbKeySaved ? "API key saved" : "No API key saved") {
                    TVTmdbSettingsView(container: container)
                }
            }
            Section("Storage") {
                TVSettingsFactRow(
                    label: "Library on this device",
                    value: SettingsStatusLogicV2.storageText(bytes: storageBytes))
                Text("Channels, films, guide data, favourites and resume positions, in this TV's own store. Playlists are re-fetched from their hosts; nothing here is uploaded anywhere.")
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
                    value: icloudSync.isICloudAvailable ? "Available" : "Not available")
                Text("This TV and the iPhone app have separate iCloud key-value stores — different apps, different store identities — so settings, profiles and sources do not cross between them, and neither device can overwrite the other. What syncs here is this TV app's own settings across Apple TVs signed in to the same account: the Guide and On Demand toggles and defaults, the active profile and every profile's settings, and each playlist's VPN-only flag and header overrides.")
                    .foregroundStyle(.secondary)
                Text("Never syncs, anywhere: passwords and tokens (Keychain, on the device that entered them), the TMDB key, playlist contents, favourites and resume positions. To set this TV up like the iPhone, import a config — Settings → Data → Import config.")
                    .foregroundStyle(.secondary)
                Text("This is Apple's iCloud Key-Value Storage — no server of ours, and no server of anyone's.")
                    .foregroundStyle(.secondary)
                Button("Sync now") { Task { await icloudSync.syncNow() } }
                    .disabled(!icloudSync.isICloudAvailable)
                if let last = icloudSync.lastSyncAt {
                    Text("Last synced \(last.formatted(date: .abbreviated, time: .shortened)).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let note = icloudSync.lastSyncNote {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("iCloud sync")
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
                Text("Deletes the saved TMDB details, Where to watch, recommendations and provider list. The next time a film is opened the app fetches them again. The key, favourites, playlists and resume positions are not touched.")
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
            Section {
                Text("A private TV guide and player. It ships with no channels or films — you add your own playlists. Your playlists, favorites, and watch history stay on this device.")
                    .foregroundStyle(.secondary)
                Text("This Apple TV keeps its own sources, profiles and library — the iPhone's do not sync to it. The fast way to set it up is Settings → Data → Import config. Diagnostics live in Playback: the proxy log has every request the local proxy made this session.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("About")
    }
}

#endif // os(tvOS)
