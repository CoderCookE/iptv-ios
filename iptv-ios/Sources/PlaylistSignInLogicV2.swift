// PlaylistSignInLogicV2.swift
//
// The playlist sign-in rules, in one place — M11e of
// the rebuild (docs/REBUILD.md B.7). Until here they
// lived inline in the iPhone's playlist detail and,
// in a second copy, its Add Playlist sheet; the Apple
// TV gaining sign-in entry would have made a third
// and fourth. The rules themselves are the iPhone's,
// unchanged in substance:
//
//   - three kinds: none, Basic (username + password),
//     Bearer (a token, or a full "Scheme value" header);
//   - a blank secret field keeps the saved secret ONLY
//     when the kind did not change and a secret is
//     really in the Keychain — a new kind, or a kind
//     whose secret never arrived (a synced definition
//     carries kind + username and deliberately no
//     secret, SetupSyncV2), needs the secret typed;
//   - "No sign-in" deletes the Keychain secret and
//     clears the row's kind and username;
//   - on Add, an Xtream address that already carries
//     its username and password in the query needs no
//     separate sign-in (the fetch authenticates from
//     the query), and auth is all-or-nothing: a kind
//     with no secret typed is refused, never saved to
//     fail on every refresh.
//
// Two deliberate tightenings over the inline copies,
// both invisible in normal use: a Bearer sign-in no
// longer keeps a stale Basic username on the row (the
// detail used to be able to read "Bearer token as
// someone"), and a whitespace-only secret field is
// blank for the dirty check too, not only at save.
//
// This file decides, and carries the one application
// of a decision (kind + username on the row, the
// secret only through KeychainHelper) so no form
// re-derives either half; it never touches the
// network or a model context. A typed secret
// exists here only as the value being handed to that
// one call. Nothing here logs, and no message ever
// carries a secret. Shared sources, no platform gate,
// so the iOS tests pin the rules the TV form runs.

import Foundation

enum PlaylistSignInLogicV2 {

    /// What a playlist already has: the row's kind and
    /// username, and whether the Keychain really holds
    /// a secret for its slug (presence only — the form
    /// never reads the secret itself).
    struct Saved: Equatable, Sendable {
        var kind: PlaylistAuthKind
        var username: String
        var hasSecret: Bool

        init(kind: PlaylistAuthKind, username: String, hasSecret: Bool) {
            self.kind = kind
            self.username = username
            self.hasSecret = hasSecret
        }
    }

    /// What happens to the Keychain secret when a
    /// decision is applied.
    enum SecretAction: Equatable, Sendable {
        /// Leave the saved secret exactly as it is.
        case keep
        /// Delete the saved secret ("No sign-in").
        case delete
        /// Store this typed secret, replacing any saved
        /// one. The only place a secret value travels.
        case store(String)
    }

    /// One sign-in to apply: kind + username for the
    /// row, and the Keychain's instruction.
    struct Decision: Equatable, Sendable {
        var kind: PlaylistAuthKind
        var username: String
        var secret: SecretAction
    }

    /// A form either saves or is refused with the
    /// sentence the form shows. The sentence names the
    /// missing field, never any typed value.
    enum Outcome: Equatable, Sendable {
        case save(Decision)
        case refuse(String)
    }

    // MARK: - Trimming (the forms' one definition)

    static func trimmedUsername(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces)
    }

    static func trimmedSecret(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Editing an existing playlist

    /// True when the edit form differs from the saved
    /// state, so Save has something to do. The username
    /// counts only for Basic (it is the only kind that
    /// shows the field), and a typed secret always
    /// counts — that is what lets a synced definition,
    /// Basic + username with no secret on this device,
    /// be completed by typing the password alone.
    static func isDirty(saved: Saved, kind: PlaylistAuthKind,
                        username: String, typedSecret: String) -> Bool {
        if kind != saved.kind { return true }
        if !trimmedSecret(typedSecret).isEmpty { return true }
        return kind == .basic
            && trimmedUsername(username) != saved.username
    }

    /// True when leaving the secret field blank would
    /// keep a saved secret — the same test the field's
    /// placeholder ("leave blank to keep the saved
    /// one") and the save below both read, so the form
    /// can never promise what the save refuses.
    static func blankSecretKeepsSaved(saved: Saved,
                                      kind: PlaylistAuthKind) -> Bool {
        kind != .none && kind == saved.kind && saved.hasSecret
    }

    /// The detail form's save.
    static func editOutcome(saved: Saved, kind: PlaylistAuthKind,
                            username: String,
                            typedSecret: String) -> Outcome {
        if kind == .none {
            return .save(Decision(kind: .none, username: "",
                                  secret: .delete))
        }
        let secret = trimmedSecret(typedSecret)
        if secret.isEmpty {
            guard blankSecretKeepsSaved(saved: saved, kind: kind) else {
                return .refuse(missingSecretMessage(kind: kind))
            }
            return .save(Decision(
                kind: kind,
                username: kind == .basic ? trimmedUsername(username) : "",
                secret: .keep))
        }
        return .save(Decision(
            kind: kind,
            username: kind == .basic ? trimmedUsername(username) : "",
            secret: .store(secret)))
    }

    // MARK: - Adding a playlist

    /// True when the address itself carries an Xtream
    /// username and password, so a separate sign-in is
    /// not needed and would be ignored by the fetch.
    static func addressCarriesCredentials(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString.trimmingCharacters(
            in: .whitespacesAndNewlines)) else { return false }
        return XtreamURL.isXtream(url) && XtreamURL.hasQueryCredentials(url)
    }

    /// The Add form's sign-in, decided BEFORE the
    /// address is validated, because the validation
    /// request is the first thing that needs it: an
    /// authenticated playlist answers 401 without the
    /// header, and a bare Xtream server address cannot
    /// become a get.php URL at all without a Basic
    /// username and password (XtreamURL.request builds
    /// it from the Authorization header). A refused
    /// sign-in therefore never reaches the network, and
    /// a typed secret is stored by the caller only
    /// after validation succeeds — a wrong password is
    /// never kept.
    static func addOutcome(urlString: String, kind: PlaylistAuthKind,
                           username: String,
                           typedSecret: String) -> Outcome {
        if kind == .none || addressCarriesCredentials(urlString) {
            return .save(Decision(kind: .none, username: "",
                                  secret: .delete))
        }
        let secret = trimmedSecret(typedSecret)
        guard !secret.isEmpty else {
            return .refuse(missingSecretMessage(kind: kind))
        }
        return .save(Decision(
            kind: kind,
            username: kind == .basic ? trimmedUsername(username) : "",
            secret: .store(secret)))
    }

    /// The Authorization header a decision validates
    /// with, or nil for no sign-in. Only a typed secret
    /// can build one — an edit that keeps the saved
    /// secret resolves auth at fetch time from the
    /// Keychain instead (AuthenticatedFetch), which is
    /// why this is the Add path's helper.
    static func authorizationHeader(for decision: Decision) -> String? {
        guard case .store(let secret) = decision.secret else { return nil }
        return KeychainHelper.authorizationHeader(
            kind: decision.kind, username: decision.username,
            secret: secret)
    }

    // MARK: - The row and the Keychain, once

    /// A playlist's saved state for a form: the row's
    /// kind and username, and the Keychain asked
    /// directly whether a secret is really there.
    static func savedState(of playlist: PlaylistV2) -> Saved {
        Saved(kind: playlist.authKind,
              username: playlist.authUsername,
              hasSecret: KeychainHelper.hasPlaylistSecret(
                forSlug: playlist.slug))
    }

    /// Apply a decision: kind + username on the row
    /// (never the secret — B.8.2), and the Keychain
    /// told to keep, delete, or store. The caller saves
    /// its model context immediately behind this and
    /// owns what happens next (the detail refreshes
    /// through the runner; Add calls this only after
    /// validation succeeded, so a wrong password is
    /// never stored).
    static func apply(_ decision: Decision, to playlist: PlaylistV2) {
        playlist.authKind = decision.kind
        playlist.authUsername = decision.username
        switch decision.secret {
        case .keep:
            break
        case .delete:
            KeychainHelper.deletePlaylistSecret(forSlug: playlist.slug)
        case .store(let secret):
            KeychainHelper.setPlaylistSecret(secret, forSlug: playlist.slug)
        }
    }

    // MARK: - Words

    static func missingSecretMessage(kind: PlaylistAuthKind) -> String {
        kind == .basic
            ? "Add the password for this sign-in, or set Sign-in back to “No sign-in”."
            : "Add the token for this sign-in, or set Sign-in back to “No sign-in”."
    }

    /// The secret field's label: it says whether blank
    /// keeps a saved secret, from the same test the
    /// save runs.
    static func secretFieldLabel(saved: Saved,
                                 kind: PlaylistAuthKind) -> String {
        if blankSecretKeepsSaved(saved: saved, kind: kind) {
            return kind == .basic
                ? "New password (leave blank to keep the saved one)"
                : "New token (leave blank to keep the saved one)"
        }
        return kind == .basic ? "Password" : "Bearer token"
    }
}
