// AddPlaylistViewV2.swift
//
// Add Playlist sheet on the v2 store — Milestone 6 of
// the rebuild (docs/REBUILD.md B.7): v1's AddPlaylistView
// carried onto PlaylistV2, same rules:
//
//   - the URL is validated (M3UValidator: HTTP 200 + a
//     real #EXTM3U, entry count returned) BEFORE anything
//     is saved, with the typed sign-in applied to the
//     validation request;
//   - an Xtream URL that already carries its credentials
//     in the query is treated as no sign-in (the fetch
//     authenticates from the query and ignores a header);
//   - auth is all-or-nothing: a kind with no secret is
//     refused here, not saved to fail on every refresh;
//   - the secret is written to the Keychain only after
//     validation succeeds — a wrong password never gets
//     stored; the row carries kind + username only
//     (B.8.2);
//   - the slug is "user-<UUID>", as in v1.
//
// The ICloudSettingsSync push after saving is here as
// of M10: the engine's payload was ported to the v2
// rows, so the new playlist's VPN-only flag syncs as
// it did in v1 (through M9 the line was deliberately
// absent — see the M6 doc amendment).

#if os(iOS)
import SwiftUI
import SwiftData

struct AddPlaylistViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var urlString: String = ""
    @State private var kind: PlaylistKind
    @State private var authKind: PlaylistAuthKind = .none
    @State private var authUsername: String = ""
    @State private var authSecret: String = ""
    @State private var vpnOnly: Bool = false
    @State private var isValidating: Bool = false
    /// The check in flight (Dec 11, 2026 freeze fix,
    /// the TV form's twin): leaving the sheet cancels
    /// the download and scan instead of adding a
    /// source behind the user's back.
    @State private var validationTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var successMessage: String?

    init(initialKind: PlaylistKind = .live) {
        _kind = State(initialValue: initialKind)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Playlist URL (.m3u or .m3u8)", text: $urlString)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if PlaylistSignInLogicV2.addressCarriesCredentials(urlString) {
                    Text("This Xtream URL already carries its username and password — a separate sign-in below is not needed and will be ignored.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let bareURL = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
                   XtreamURL.isBareServer(bareURL) {
                    if authKind == .basic {
                        Text("This is an Xtream server address, not a playlist — with the username and password below, the app will fetch get.php from this server (…/get.php?username=…&password=<redacted>&type=m3u_plus&output=m3u8). No get.php needed in the address.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This is an Xtream server address, not a playlist — a username and password are needed. Pick Basic sign-in below and the app will fetch get.php from this server with them.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Picker("Type", selection: $kind) {
                    ForEach(PlaylistKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                if kind == .both {
                    Text("Live + On Demand: direct video files in this playlist become films; HLS streams and other entries become channels. .m3u8 entries are always channels — put a VOD HLS file in a pure On Demand playlist instead.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Sign-in (optional)") {
                    Picker("Sign-in", selection: $authKind) {
                        ForEach(PlaylistAuthKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    if authKind == .basic {
                        TextField("Username", text: $authUsername)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("Password", text: $authSecret)
                            .textContentType(.password)
                    } else if authKind == .bearer {
                        SecureField("Bearer <redacted> (or a full “Scheme value” header)", text: $authSecret)
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Text("The password or token is saved in the Keychain on this device — never in the playlist, never shown again. The local proxy sends it when fetching this playlist and its streams.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("VPN") {
                    Toggle("Only when VPN is connected", isOn: $vpnOnly)
                    Text("When on, this source is shown locked and cannot play unless a VPN is detected. Detection is a heuristic — iOS has no API that reports whether any VPN is connected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if let successMessage {
                    Text(successMessage).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(kind == .vod ? "Add On Demand playlist" : "Add Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { addPlaylist() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || urlString.trimmingCharacters(in: .whitespaces).isEmpty
                                  || isValidating)
                }
            }
        }
        .onDisappear { validationTask?.cancel() }
    }

    private func addPlaylist() {
        isValidating = true
        errorMessage = nil
        successMessage = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        // The shared sign-in rules (PlaylistSignInLogicV2,
        // M11e): a query-credentialed Xtream address needs
        // no separate sign-in, auth is all-or-nothing, and
        // the decision builds the header validation runs
        // with — a bare Xtream server becomes its get.php
        // URL from exactly this header.
        let decision: PlaylistSignInLogicV2.Decision
        switch PlaylistSignInLogicV2.addOutcome(
            urlString: trimmedURL, kind: authKind,
            username: authUsername, typedSecret: authSecret) {
        case .refuse(let message):
            isValidating = false
            errorMessage = message
            return
        case .save(let decided):
            decision = decided
        }
        let authorization = PlaylistSignInLogicV2.authorizationHeader(
            for: decision)
        validationTask = Task {
            do {
                let entries = try await M3UValidator.validate(urlString: trimmedURL, authorization: authorization)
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
                try modelContext.save()
                // The new playlist's VPN-only flag is part
                // of what syncs (M10: the engine reads v2
                // rows now, as v1's did).
                ICloudSettingsSync.shared.pushSoon()
                // Only now, after validation succeeded:
                // a wrong password is never stored.
                PlaylistSignInLogicV2.apply(decision, to: playlist)
                isValidating = false
                successMessage = "Added “\(trimmedName)” — \(entries) entries."
                // Close shortly after success so the user sees the confirmation.
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            } catch is CancellationError {
                isValidating = false
            } catch {
                isValidating = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
#endif // os(iOS)
