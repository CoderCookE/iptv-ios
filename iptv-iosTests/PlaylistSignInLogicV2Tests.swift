// PlaylistSignInLogicV2Tests.swift
//
// M11e: the playlist sign-in rules both platforms'
// forms run (PlaylistSignInLogicV2), extracted from
// the iPhone detail and Add sheet when the Apple TV
// gained the same forms. What must never drift:
//
//   - blank keeps a saved secret ONLY for the same
//     kind with a secret really present — the synced
//     definition (Basic + username, no secret on this
//     device) and every kind change need it typed;
//   - "No sign-in" deletes the secret and clears the
//     row, whatever was typed;
//   - a typed secret is the only thing ever stored,
//     trimmed, and a refusal never carries it;
//   - on Add, a query-credentialed Xtream address
//     needs no sign-in, a bare Xtream server or any
//     authenticated address validates WITH the typed
//     header, and a kind with no secret is refused
//     before the network.
//
// Every credential below is an obvious test value for
// example hosts; nothing real is ever in a test.

import Foundation
import Testing
@testable import iptv_ios

struct PlaylistSignInLogicV2Tests {

    private typealias Logic = PlaylistSignInLogicV2

    private func saved(_ kind: PlaylistAuthKind, _ username: String = "",
                       secret: Bool = false) -> Logic.Saved {
        Logic.Saved(kind: kind, username: username, hasSecret: secret)
    }

    // MARK: - Blank-secret rules

    @Test func blankKeepsSameKindSavedSecret() {
        let outcome = Logic.editOutcome(
            saved: saved(.basic, "viewer", secret: true),
            kind: .basic, username: "viewer", typedSecret: "")
        #expect(outcome == .save(.init(
            kind: .basic, username: "viewer", secret: .keep)))
    }

    @Test func blankKeepsSecretWhileUsernameChanges() {
        // Correcting a username must not demand the
        // password again — the saved one still applies.
        let outcome = Logic.editOutcome(
            saved: saved(.basic, "vewier", secret: true),
            kind: .basic, username: " viewer ", typedSecret: "   ")
        #expect(outcome == .save(.init(
            kind: .basic, username: "viewer", secret: .keep)))
    }

    @Test func syncedDefinitionWithoutSecretNeedsItTyped() {
        // The M11e fixture: SetupSyncV2 delivered Basic +
        // username and deliberately no secret. Blank is
        // refused; typing the password alone completes it.
        let synced = saved(.basic, "viewer", secret: false)
        #expect(Logic.editOutcome(saved: synced, kind: .basic,
                                  username: "viewer", typedSecret: "")
                == .refuse(Logic.missingSecretMessage(kind: .basic)))
        #expect(Logic.editOutcome(saved: synced, kind: .basic,
                                  username: "viewer",
                                  typedSecret: " test-pass ")
                == .save(.init(kind: .basic, username: "viewer",
                               secret: .store("test-pass"))))
        // And the form knows there is something to save.
        #expect(!Logic.isDirty(saved: synced, kind: .basic,
                               username: "viewer", typedSecret: ""))
        #expect(Logic.isDirty(saved: synced, kind: .basic,
                              username: "viewer", typedSecret: "x"))
        #expect(Logic.secretFieldLabel(saved: synced, kind: .basic)
                == "Password")
    }

    @Test func kindChangeNeverInheritsTheOldSecret() {
        // A Basic password is not a Bearer token, and a
        // token is not a password: blank is refused both
        // ways even though a secret exists.
        #expect(Logic.editOutcome(
            saved: saved(.basic, "viewer", secret: true),
            kind: .bearer, username: "viewer", typedSecret: "")
            == .refuse(Logic.missingSecretMessage(kind: .bearer)))
        #expect(Logic.editOutcome(
            saved: saved(.bearer, secret: true),
            kind: .basic, username: "viewer", typedSecret: "")
            == .refuse(Logic.missingSecretMessage(kind: .basic)))
        #expect(Logic.editOutcome(
            saved: saved(.none),
            kind: .basic, username: "viewer", typedSecret: "")
            == .refuse(Logic.missingSecretMessage(kind: .basic)))
    }

    // MARK: - Kind transitions

    @Test func noSignInDeletesSecretAndClearsRow() {
        for before in [saved(.basic, "viewer", secret: true),
                       saved(.bearer, secret: true),
                       saved(.basic, "viewer", secret: false)] {
            #expect(Logic.editOutcome(
                saved: before, kind: .none,
                username: "viewer", typedSecret: "typed-but-ignored")
                == .save(.init(kind: .none, username: "",
                               secret: .delete)))
        }
    }

    @Test func bearerDropsAStaleBasicUsername() {
        #expect(Logic.editOutcome(
            saved: saved(.basic, "viewer", secret: true),
            kind: .bearer, username: "viewer",
            typedSecret: "test-token")
            == .save(.init(kind: .bearer, username: "",
                           secret: .store("test-token"))))
    }

    @Test func typedSecretReplacesTheSavedOne() {
        #expect(Logic.editOutcome(
            saved: saved(.basic, "viewer", secret: true),
            kind: .basic, username: "viewer",
            typedSecret: "new-test-pass")
            == .save(.init(kind: .basic, username: "viewer",
                           secret: .store("new-test-pass"))))
        #expect(Logic.secretFieldLabel(
            saved: saved(.basic, "viewer", secret: true), kind: .basic)
            == "New password (leave blank to keep the saved one)")
        #expect(Logic.secretFieldLabel(
            saved: saved(.basic, "viewer", secret: true), kind: .bearer)
            == "Bearer token")
    }

    @Test func dirtyReadsOnlyWhatTheKindShows() {
        let basic = saved(.basic, "viewer", secret: true)
        #expect(!Logic.isDirty(saved: basic, kind: .basic,
                               username: " viewer ", typedSecret: "  "))
        #expect(Logic.isDirty(saved: basic, kind: .basic,
                              username: "other", typedSecret: ""))
        #expect(Logic.isDirty(saved: basic, kind: .none,
                              username: "viewer", typedSecret: ""))
        // A leftover username behind "No sign-in" or a
        // token is not an edit.
        #expect(!Logic.isDirty(saved: saved(.none), kind: .none,
                               username: "leftover", typedSecret: ""))
        #expect(!Logic.isDirty(saved: saved(.bearer, secret: true),
                               kind: .bearer, username: "leftover",
                               typedSecret: ""))
    }

    // MARK: - Add

    @Test func addRefusesAKindWithNoSecret() {
        #expect(Logic.addOutcome(
            urlString: "https://panel.example.com",
            kind: .basic, username: "viewer", typedSecret: " ")
            == .refuse(Logic.missingSecretMessage(kind: .basic)))
        #expect(Logic.addOutcome(
            urlString: "https://example.com/list.m3u",
            kind: .bearer, username: "", typedSecret: "")
            == .refuse(Logic.missingSecretMessage(kind: .bearer)))
    }

    @Test func addPublicPlaylistHasNoSignIn() {
        #expect(Logic.addOutcome(
            urlString: "https://example.com/list.m3u",
            kind: .none, username: "", typedSecret: "")
            == .save(.init(kind: .none, username: "", secret: .delete)))
    }

    @Test func addQueryCredentialedXtreamIgnoresSeparateSignIn() {
        let url = "https://panel.example.com/get.php?username=viewer&password=test-pass&type=m3u_plus"
        #expect(Logic.addressCarriesCredentials(url))
        #expect(Logic.addOutcome(
            urlString: url, kind: .basic, username: "someone",
            typedSecret: "other-test-pass")
            == .save(.init(kind: .none, username: "", secret: .delete)))
        // A sanitized (synced-shape) address does NOT
        // carry credentials: username without password
        // still needs the sign-in.
        #expect(!Logic.addressCarriesCredentials(
            "https://panel.example.com/get.php?username=viewer&type=m3u_plus"))
    }

    @Test func addBareXtreamValidatesWithTheTypedBasicHeader() {
        // The whole point of Add sign-in on TV: the bare
        // server cannot become a get.php URL until the
        // header exists, so the decision must be able to
        // build exactly the header XtreamURL reads back.
        guard case .save(let decision) = Logic.addOutcome(
            urlString: "https://panel.example.com",
            kind: .basic, username: " viewer ",
            typedSecret: "test-pass") else {
            Issue.record("bare Xtream with a typed sign-in was refused")
            return
        }
        let header = Logic.authorizationHeader(for: decision)
        let credentials = XtreamURL.basicCredentials(from: header)
        #expect(credentials?.username == "viewer")
        #expect(credentials?.password == "test-pass")
        let request = XtreamURL.request(
            urlString: "https://panel.example.com",
            authorization: header, timeout: 20)
        #expect(request?.url?.lastPathComponent == "get.php")
    }

    @Test func addSanitizedXtreamIsCompletedFromTheSignIn() {
        // A synced get.php (username kept, password
        // stripped) works the moment the Basic secret
        // exists — fetch-time completion, pinned here at
        // the seam M11e depends on.
        guard case .save(let decision) = Logic.addOutcome(
            urlString: "https://panel.example.com/get.php?username=viewer&type=m3u_plus",
            kind: .basic, username: "viewer",
            typedSecret: "test-pass"),
              let url = URL(string: "https://panel.example.com/get.php?username=viewer&type=m3u_plus")
        else {
            Issue.record("sanitized Xtream sign-in was refused")
            return
        }
        let completed = XtreamURL.completingQueryCredentials(
            url, authorization: Logic.authorizationHeader(for: decision))
        #expect(XtreamURL.hasQueryCredentials(completed))
    }

    @Test func bearerHeaderAndNoHeaderWithoutATypedSecret() {
        guard case .save(let decision) = Logic.addOutcome(
            urlString: "https://example.com/list.m3u",
            kind: .bearer, username: "ignored",
            typedSecret: "test-token") else {
            Issue.record("bearer add was refused")
            return
        }
        #expect(decision.username == "")
        #expect(Logic.authorizationHeader(for: decision)
                == "Bearer test-token")
        // Keep/delete decisions never build a header out
        // of thin air — a saved secret resolves from the
        // Keychain at fetch time, not through a form.
        #expect(Logic.authorizationHeader(for: .init(
            kind: .basic, username: "viewer", secret: .keep)) == nil)
        #expect(Logic.authorizationHeader(for: .init(
            kind: .none, username: "", secret: .delete)) == nil)
    }

    @Test func refusalsNeverCarryATypedValue() {
        // The only refusal is a missing secret, and its
        // sentence is fixed text — no username, no address.
        let outcome = Logic.addOutcome(
            urlString: "https://panel.example.com",
            kind: .basic, username: "very-distinctive-name",
            typedSecret: "")
        #expect(outcome == .refuse(Logic.missingSecretMessage(kind: .basic)))
        #expect(!Logic.missingSecretMessage(kind: .basic)
            .contains("very-distinctive-name"))
    }
}
