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
         onDeleted: @escaping () -> Void) {
        self.playlist = playlist
        self.profile = profile
        self.runner = runner
        self.admin = admin
        self.onDeleted = onDeleted
        _editAuthKind = State(initialValue: playlist.authKind)
        _editAuthUsername = State(initialValue: playlist.authUsername)
        _editRefererOverride = State(initialValue: playlist.refererOverride)
        _editUserAgentOverride = State(initialValue: playlist.userAgentOverride)
    }

    /// Whether a secret is saved for this playlist's slug
    /// (asked of the Keychain directly — see the header).
    private var hasAuthSecret: Bool {
        KeychainHelper.hasPlaylistSecret(forSlug: playlist.slug)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Type", value: playlist.kind.label)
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
                        if !hasAuthSecret {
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
                        SecureField(hasAuthSecret && editAuthKind == playlist.authKind
                                    ? "New password (leave blank to keep the saved one)"
                                    : "Password", text: $editAuthSecret)
                            .textContentType(.password)
                    } else if editAuthKind == .bearer {
                        SecureField(hasAuthSecret && editAuthKind == playlist.authKind
                                    ? "New token (leave blank to keep the saved one)"
                                    : "Bearer <redacted>", text: $editAuthSecret)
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
                    Button("Delete playlist", role: .destructive) {
                        deletePlaylist()
                    }
                }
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

    /// True when the sign-in form differs from the saved state.
    private var authDirty: Bool {
        editAuthKind != playlist.authKind
            || editAuthUsername.trimmingCharacters(in: .whitespaces) != playlist.authUsername
            || !editAuthSecret.isEmpty
    }

    /// Save the sign-in form (v1's rules): "No sign-in"
    /// removes the saved secret; a new kind, or a kind
    /// with no secret saved yet, needs a secret typed in;
    /// leaving the field blank keeps the saved one.
    private func saveAuth() {
        let username = editAuthUsername.trimmingCharacters(in: .whitespaces)
        let secret = editAuthSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if editAuthKind == .none {
            KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
            playlist.authKind = .none
            playlist.authUsername = ""
            try? modelContext.save()
            authIsError = false
            authMessage = "Sign-in removed — refreshing playlist…"
            refreshPlaylistAfterAuthChange()
            return
        }
        let keepingSecret = secret.isEmpty && hasAuthSecret && editAuthKind == playlist.authKind
        guard keepingSecret || !secret.isEmpty else {
            authIsError = true
            authMessage = editAuthKind == .basic
                ? "Add the password, or set Sign-in back to “No sign-in”."
                : "Add the token, or set Sign-in back to “No sign-in”."
            return
        }
        playlist.authKind = editAuthKind
        playlist.authUsername = username
        if !secret.isEmpty {
            KeychainHelper.setPlaylistSecret(secret, forSlug: playlist.slug)
        }
        editAuthSecret = ""
        try? modelContext.save()
        authIsError = false
        authMessage = "Sign-in saved — refreshing playlist…"
        refreshPlaylistAfterAuthChange()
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
    private func deletePlaylist() {
        let slug = playlist.slug
        let admin = admin
        KeychainHelper.deletePlaylistSecret(forSlug: slug)
        modelContext.delete(playlist)
        try? modelContext.save()
        Task {
            _ = await admin.purgePlaylist(slug: slug)
        }
        onDeleted()
        dismiss()
    }
}
#endif // os(iOS)
