// PlaylistDetailViewV2.swift
//
// One v2 playlist's details — Milestone 6 of the rebuild
// (docs/REBUILD.md B.7): v1's PlaylistDetailView carried
// onto PlaylistV2, same sections and rules:
//
//   - Enabled writes the active profile's per-source map
//     (ProfileStoreV2), never the playlist row — or the
//     row itself when there is no profile;
//   - the sign-in form: pick a kind, type the new secret,
//     Save — leaving the secret blank keeps the saved one
//     (KeychainHelper.hasPlaylistSecret(forSlug:) asked
//     directly; v1 asked it through a model getter that
//     hid the Keychain call — L7's family, not carried
//     over). Saving "No sign-in" removes the secret;
//   - saving re-fetches the playlist immediately, through
//     the shared GuideLoadRunner. v1's stated reason —
//     stored rows carry the old Authorization header
//     baked in — no longer holds in v2 (auth resolves at
//     fetch/play time, B.8.2), but the refresh stays: it
//     proves the new sign-in works and replaces rows the
//     old sign-in fetched, and a failure is reported
//     plainly with the sign-in itself still saved;
//   - Delete runs the catalog cascade in
//     SourceAdminService, deletes the Keychain secret,
//     and deletes the row.

#if os(iOS)
import SwiftUI
import SwiftData

struct PlaylistDetailViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    let playlist: PlaylistV2
    /// The active profile, for the Enabled toggle.
    let profile: ViewingProfileV2?
    /// The shared load runner, for the post-sign-in
    /// refresh (the host's pair, via Settings).
    let runner: GuideLoadRunner
    /// The catalog purge service, for Delete.
    let admin: SourceAdminService
    /// Called after a delete, so Settings closes the sheet.
    let onDeleted: () -> Void
    /// Stored titles for this playlist, from Settings'
    /// held FilmCatalogService counts (nil until counted
    /// or for a live-only source). Channels are counted
    /// here, once, through the admin actor.
    var titleCount: Int? = nil
    @State private var channelCount: Int?
    @State private var refreshMessage: String?
    @State private var isRefreshing = false
    @State private var showingDeleteConfirm = false
    @State private var showingClearConfirm = false

    @StateObject private var vpnMonitor = VpnMonitor.shared
    @State private var editAuthKind: PlaylistAuthKind
    @State private var editAuthUsername: String
    @State private var editAuthSecret: String = ""
    @State private var authMessage: String?
    @State private var authIsError: Bool = false
    @State private var editRefererOverride: String
    @State private var editUserAgentOverride: String
    @State private var headersMessage: String?

    init(playlist: PlaylistV2, profile: ViewingProfileV2? = nil,
         runner: GuideLoadRunner, admin: SourceAdminService,
         titleCount: Int? = nil,
         onDeleted: @escaping () -> Void) {
        self.playlist = playlist
        self.profile = profile
        self.runner = runner
        self.admin = admin
        self.titleCount = titleCount
        self.onDeleted = onDeleted
        _editAuthKind = State(initialValue: playlist.authKind)
        _editAuthUsername = State(initialValue: playlist.authUsername)
        _editRefererOverride = State(initialValue: playlist.refererOverride)
        _editUserAgentOverride = State(initialValue: playlist.userAgentOverride)
    }

    /// The saved sign-in as the shared rules read it
    /// (PlaylistSignInLogicV2, M11e): row kind +
    /// username, and the Keychain asked directly
    /// whether a secret is really there.
    private var savedAuth: PlaylistSignInLogicV2.Saved {
        PlaylistSignInLogicV2.savedState(of: playlist)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Source") {
                    LabeledContent("Type", value: playlist.kind.label)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Address")
                        Text(SettingsStatusLogicV2.displayURL(playlist.url))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if !playlist.epgURL.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(playlist.epgLabel.isEmpty ? "Guide (EPG)" : "Guide (EPG) · \(playlist.epgLabel)")
                            Text(SettingsStatusLogicV2.displayURL(playlist.epgURL))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            if let error = playlist.epgLastFetchError {
                                Text("Guide last failed: \(error)")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            } else if let fetched = playlist.epgLastFetchedAt {
                                Text("Guide loaded \(fetched, style: .relative) ago")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let counts = SettingsStatusLogicV2.countsText(
                        isLive: playlist.kind.isLive, isVod: playlist.kind.isVod,
                        channels: channelCount, titles: titleCount) {
                        LabeledContent("Stored", value: counts)
                    }
                }
                Section {
                    Toggle("Enabled", isOn: Binding(
                        get: { ProfileStoreV2.isPlaylistEnabled(playlist, profile: profile) },
                        set: { newValue in
                            if let profile {
                                ProfileStoreV2.setPlaylistEnabled(newValue, for: playlist, profile: profile, context: modelContext)
                            } else {
                                playlist.isEnabled = newValue
                                try? modelContext.save()
                            }
                        }
                    ))
                    if let error = playlist.lastFetchError {
                        Text("Last load failed: \(error)")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    } else if let fetched = playlist.lastFetchedAt {
                        Text("Last loaded \(fetched, style: .relative) ago")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button(isRefreshing ? "Refreshing…" : playlist.lastFetchedAt == nil ? "Load now" : "Refresh now") {
                        refreshNow()
                    }
                    .disabled(isRefreshing)
                    if playlist.kind.isLive {
                        Button("Refresh guide (EPG)") {
                            let runner = runner
                            let playlist = playlist
                            Task { await runner.refreshGuide(playlist) }
                        }
                        if playlist.epgURL.isEmpty {
                            Text("No guide address stored - an Xtream panel's is derived from its playlist address when the guide refreshes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let refreshMessage {
                        Text(refreshMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    NavigationLink("Categories") {
                        PlaylistCategoriesViewV2(playlist: playlist, profile: profile)
                    }
                }
                Section("Sign-in") {
                    if let bareURL = URL(string: playlist.url), XtreamURL.isBareServer(bareURL) {
                        if playlist.authKind == .basic {
                            Text("This playlist is an Xtream server address — the app fetches get.php from this server with the sign-in below. No get.php needed in the address.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("This playlist is an Xtream server address, not a playlist — a username and password are needed before it can be fetched. Pick Basic sign-in below.")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    if playlist.authKind != .none {
                        Text("Sign-in saved: \(playlist.authKind.label)\(playlist.authUsername.isEmpty ? "" : " as \(playlist.authUsername)")")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if !savedAuth.hasSecret {
                            Text("The secret for this sign-in is missing — save it again below.")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    Picker("Sign-in", selection: $editAuthKind) {
                        ForEach(PlaylistAuthKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    if editAuthKind == .basic {
                        TextField("Username", text: $editAuthUsername)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField(PlaylistSignInLogicV2.secretFieldLabel(
                                        saved: savedAuth, kind: editAuthKind),
                                    text: $editAuthSecret)
                            .textContentType(.password)
                    } else if editAuthKind == .bearer {
                        SecureField(PlaylistSignInLogicV2.secretFieldLabel(
                                        saved: savedAuth, kind: editAuthKind),
                                    text: $editAuthSecret)
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Button("Save sign-in") { saveAuth() }
                        .disabled(!authDirty)
                    if let authMessage {
                        Text(authMessage)
                            .font(.subheadline)
                            .foregroundStyle(authIsError ? Color.red : Color.secondary)
                    }
                    Text("The password or token is in the Keychain on this device — it is never shown, never stored with the playlist, and never synced. Saving “No sign-in” removes the saved secret.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Request headers") {
                    TextField("Referer — e.g. https://example.com/", text: $editRefererOverride)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    TextField("User-Agent — e.g. Mozilla/5.0 …", text: $editUserAgentOverride)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("Save headers") { saveHeaders() }
                        .disabled(!headersDirty)
                    if !playlist.headerOverrides.isEmpty {
                        Button("Clear headers", role: .destructive) { clearHeaders() }
                    }
                    if let headersMessage {
                        Text(headersMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("For hosts that only serve certain players. A value here wins over any Referer or User-Agent the playlist file itself supplies, for this playlist's channels, films, playlist refresh, and guide — each field on its own. Leave a field blank to keep the playlist's own headers. Playback picks a change up immediately; no refresh needed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("VPN") {
                    Toggle("Only when VPN is connected", isOn: Binding(
                        get: { playlist.vpnOnly },
                        set: { playlist.vpnOnly = $0; try? modelContext.save(); ICloudSettingsSync.shared.pushSoon() }
                    ))
                    Text(vpnMonitor.vpnState == .managedVpn
                         ? "A managed VPN is detected (\(vpnMonitor.detectedInterfaces.isEmpty ? vpnMonitor.managedConfigNames.joined(separator: ", ") : vpnMonitor.detectedInterfaces.joined(separator: ", "))), so this source can play while the toggle is on."
                         : vpnMonitor.isPrivateRelayOnly
                         ? "Only Apple Private Relay is detected — that is not a managed VPN, so while this is on the source is shown locked and cannot play. Private Relay brings up tunnel interfaces but does not tunnel the device's traffic."
                         : "No managed VPN is detected right now, so while this is on the source is shown locked and cannot play. Detection is a best-effort distinction — iOS has no API that reports whether any VPN is connected, and a VPN that sets neither scoped proxy settings nor a tunnel IPv4 address reads as Private Relay only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button("Clear downloaded catalog", role: .destructive) {
                        showingClearConfirm = true
                    }
                    Button("Remove playlist", role: .destructive) {
                        showingDeleteConfirm = true
                    }
                } footer: {
                    Text("Clearing keeps the playlist and its sign-in and deletes only what was downloaded — the known-state reset after a run of builds left a load half done. It does not sync; other devices keep their own catalogs.")
                }
            }
            .confirmationDialog("Remove “\(playlist.name)”?",
                                isPresented: $showingDeleteConfirm) {
                Button("Remove playlist", role: .destructive) { deletePlaylist() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Its channels, titles, guide data and saved sign-in go with it. Favourites and resume positions stay, but will point at a source that is gone.")
            }
            .confirmationDialog("Clear “\(playlist.name)”'s downloaded catalog?",
                                isPresented: $showingClearConfirm) {
                Button("Clear downloaded catalog", role: .destructive) { clearCatalog() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Its channels, titles and guide data on this device go; the playlist, its sign-in and your settings stay. The next load is a true first load. A large catalog clears in the background.")
            }
            .task {
                guard playlist.kind.isLive else { return }
                channelCount = await admin.channelCounts(
                    slugs: [playlist.slug]).countsBySlug[playlist.slug]
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// Refresh this one source through the shared runner
    /// and say what the row's stamps say afterwards.
    private func refreshNow() {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshMessage = nil
        let runner = runner
        let playlist = playlist
        Task {
            runner.refreshAll(targets: [playlist])
            await runner.waitForCurrentJob()
            isRefreshing = false
            refreshMessage = playlist.lastFetchError.map {
                "Could not refresh: \($0)"
            } ?? "Refreshed."
            if playlist.kind.isLive {
                channelCount = await admin.channelCounts(
                    slugs: [playlist.slug]).countsBySlug[playlist.slug]
            }
        }
    }

    /// True when the header fields differ from the saved
    /// overrides (compared trimmed — whitespace-only is
    /// empty, PlaylistHeaderOverrides' rule).
    private var headersDirty: Bool {
        PlaylistHeaderOverrides(
            referer: editRefererOverride, userAgent: editUserAgentOverride)
            != playlist.headerOverrides
    }

    /// Save the manual header overrides on the row itself
    /// (the VPN toggle's path — user-scale row work on the
    /// view's context, B.3.3; SourceAdminService owns only
    /// the catalog cascade). No refresh: overrides resolve
    /// at play / fetch time, so playback is correct on the
    /// next play and a refresh would only re-prove the
    /// playlist host at catalog scale.
    private func saveHeaders() {
        let overrides = PlaylistHeaderOverrides(
            referer: editRefererOverride, userAgent: editUserAgentOverride)
        playlist.refererOverride = overrides.referer
        playlist.userAgentOverride = overrides.userAgent
        editRefererOverride = overrides.referer
        editUserAgentOverride = overrides.userAgent
        try? modelContext.save()
        ICloudSettingsSync.shared.pushSoon()
        headersMessage = overrides.isEmpty
            ? "Headers cleared — this playlist's own headers apply again."
            : "Headers saved — they apply the next time a channel or film from this playlist plays."
    }

    private func clearHeaders() {
        editRefererOverride = ""
        editUserAgentOverride = ""
        saveHeaders()
    }

    /// True when the sign-in form differs from the saved
    /// state (the shared rules — PlaylistSignInLogicV2).
    private var authDirty: Bool {
        PlaylistSignInLogicV2.isDirty(
            saved: savedAuth, kind: editAuthKind,
            username: editAuthUsername, typedSecret: editAuthSecret)
    }

    /// Save the sign-in form through the shared rules
    /// (M11e — the TV form runs the identical decision):
    /// "No sign-in" removes the saved secret; a new kind,
    /// or a kind with no secret on this device, needs a
    /// secret typed in; leaving the field blank keeps a
    /// same-kind saved one. A refusal changes nothing.
    private func saveAuth() {
        switch PlaylistSignInLogicV2.editOutcome(
            saved: savedAuth, kind: editAuthKind,
            username: editAuthUsername, typedSecret: editAuthSecret) {
        case .refuse(let message):
            authIsError = true
            authMessage = message
        case .save(let decision):
            PlaylistSignInLogicV2.apply(decision, to: playlist)
            editAuthUsername = decision.username
            editAuthSecret = ""
            try? modelContext.save()
            authIsError = false
            authMessage = decision.kind == .none
                ? "Sign-in removed — refreshing playlist…"
                : "Sign-in saved — refreshing playlist…"
            refreshPlaylistAfterAuthChange()
        }
    }

    /// Re-fetch the playlist now that its sign-in changed,
    /// through the shared runner. The runner stamps the
    /// row: a cleared error means the refresh landed.
    private func refreshPlaylistAfterAuthChange() {
        let runner = runner
        let playlist = playlist
        Task {
            runner.refreshAll(targets: [playlist])
            await runner.waitForCurrentJob()
            if let error = playlist.lastFetchError {
                authIsError = true
                authMessage = "Sign-in saved, but the playlist could not be refreshed: \(error)"
            } else {
                authIsError = false
                authMessage = "Sign-in saved — playlist refreshed."
            }
        }
    }

    /// Delete: the catalog cascade in the admin actor,
    /// the Keychain secret, and the row itself.
    private func clearCatalog() {
        let slug = playlist.slug
        let admin = admin
        playlist.lastFetchedAt = nil
        playlist.lastFetchError = nil
        playlist.epgLastFetchedAt = nil
        playlist.epgLastFetchError = nil
        try? modelContext.save()
        channelCount = 0
        refreshMessage = "Catalog cleared — load this playlist again for a clean first load."
        Task {
            _ = await admin.purgePlaylist(slug: slug)
        }
    }

    private func deletePlaylist() {
        let slug = playlist.slug
        let admin = admin
        KeychainHelper.deletePlaylistSecret(forSlug: slug)
        modelContext.delete(playlist)
        try? modelContext.save()
        Task {
            _ = await admin.purgePlaylist(slug: slug)
        }
        ICloudSettingsSync.shared.pushSoon()
        onDeleted()
        dismiss()
    }
}

/// One On Demand (Archive / API) source's detail —
/// M11d. These rows used to be a name, a subtitle and a
/// swipe: no way to see what a source IS, load just it,
/// or delete it without a gesture. Same shape as the
/// playlist detail: what it is, on/off for the active
/// profile, load state and the load itself, delete at
/// the bottom with a confirmation.
struct OnDemandSourceDetailViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    let source: OnDemandSourceV2
    let profile: ViewingProfileV2?
    let center: GuideLoadCenter
    let admin: SourceAdminService
    var titleCount: Int? = nil
    let onDeleted: () -> Void

    @State private var loadMessage: String?
    @State private var isLoading = false
    @State private var showingDeleteConfirm = false

    var body: some View {
        NavigationStack {
            List {
                Section("Source") {
                    LabeledContent("Type", value: source.kindLabel)
                    if let collection = source.collection, !collection.isEmpty {
                        LabeledContent("Collection", value: collection)
                    }
                    if let api = source.apiBaseUrl, !api.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Address")
                            Text(SettingsStatusLogicV2.displayURL(api))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    LabeledContent("Titles", value: source.mediaType == "tv" ? "Shows" : "Movies")
                    if let titleCount {
                        LabeledContent("Stored", value: SettingsViewLogicV2.titlesText(titleCount))
                    }
                    if !source.notes.isEmpty {
                        Text(source.notes)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle("Enabled", isOn: Binding(
                        get: { ProfileStoreV2.isSourceEnabled(source, profile: profile) },
                        set: { newValue in
                            if let profile {
                                ProfileStoreV2.setSourceEnabled(newValue, id: source.id, profile: profile, context: modelContext)
                            } else {
                                source.isEnabled = newValue
                                try? modelContext.save()
                            }
                        }
                    ))
                    if let state = SettingsStatusLogicV2.loadStateText(
                        lastFetchedAt: source.lastFetchedAt,
                        lastFetchError: source.lastFetchError) {
                        Text(state)
                            .font(.subheadline)
                            .foregroundStyle(source.lastFetchError == nil ? Color.secondary : Color.red)
                    } else if let fetched = source.lastFetchedAt {
                        Text("Last loaded \(fetched, style: .relative) ago")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Button(isLoading ? "Loading…" : source.lastFetchedAt == nil ? "Load titles" : "Refresh titles") {
                        loadNow()
                    }
                    .disabled(isLoading)
                    if let loadMessage {
                        Text(loadMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("Remove source", role: .destructive) {
                        showingDeleteConfirm = true
                    }
                }
            }
            .confirmationDialog("Remove “\(source.name)”?",
                                isPresented: $showingDeleteConfirm) {
                Button("Remove source", role: .destructive) { deleteSource() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Its titles go with it, unless another source has the same title. It can be added again from Not imported yet or a config import.")
            }
            .navigationTitle(source.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// Load just this source, through the same service
    /// and load centre the missing-titles flow uses, with
    /// a dedupe pass behind new titles.
    private func loadNow() {
        guard !isLoading else { return }
        isLoading = true
        loadMessage = nil
        let container = modelContext.container
        let spec = ArchiveSourceSpecV2(source)
        center.report(slug: source.id,
                      progress: SourceLoadProgressV2(stage: .loadingChannels))
        Task {
            do {
                let result = try await ArchiveSourceService(container: container)
                    .refresh(spec: spec)
                center.finish(slug: source.id)
                if result.resolvedCount > 0 {
                    let dedupe = await DedupeService(container: container).run()
                    FilmDedupeCompletionV2.shared.record(outcome: dedupe)
                }
                loadMessage = result.resolvedCount == 0
                    ? "Loaded — nothing new."
                    : "Loaded \(result.resolvedCount) new title\(result.resolvedCount == 1 ? "" : "s")."
            } catch {
                center.finish(slug: source.id)
                loadMessage = "Could not load: \(error.localizedDescription)"
            }
            isLoading = false
        }
    }

    private func deleteSource() {
        let id = source.id
        let admin = admin
        modelContext.delete(source)
        try? modelContext.save()
        Task { _ = await admin.purgeFilmSources(slug: id) }
        ICloudSettingsSync.shared.pushSoon()
        onDeleted()
        dismiss()
    }
}

#endif // os(iOS)
