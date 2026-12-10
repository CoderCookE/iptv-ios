// LocalProxyErrorTests.swift
//
// 401/403 wording must know whether a sign-in was
// actually involved. Eric's Dec 10, 2026 TV screenshot:
// a no-auth sample channel (stream.mcquack.net, nginx
// 403 for every client) was reported as "the
// username/password were rejected… Check the sign-in
// in Settings" — a sign-in that does not exist. Pinned
// here: no-auth refusals name the real public-stream
// causes, auth-sent refusals keep the sign-in guidance,
// and credentials carried in the address itself (Xtream
// query / path forms) count as sent.

import Foundation
import Testing
@testable import iptv_ios

@MainActor
struct LocalProxyErrorTests {

    @Test func noAuth403NeverBlamesASignIn() {
        let origin = StreamOrigin(url: "http://stream.example/219/index.m3u8")
        let error = LocalProxyError.upstreamFailure(
            url: URL(string: origin.url)!, status: 403, origin: origin)
        let text = error.errorDescription ?? ""
        #expect(text.contains("HTTP 403"))
        #expect(text.contains("No sign-in was involved"))
        #expect(text.contains("region-locked"))
        #expect(!text.contains("username/password"))
        #expect(!text.contains("Check the sign-in"))
    }

    @Test func authSent403KeepsTheSignInGuidance() {
        let origin = StreamOrigin(
            url: "https://panel.example/live/1.m3u8",
            authorization: "Basic dTpw")
        let error = LocalProxyError.upstreamFailure(
            url: URL(string: origin.url)!, status: 403, origin: origin)
        let text = error.errorDescription ?? ""
        #expect(text.contains("username/password were rejected"))
        #expect(text.contains("Check the sign-in in Settings"))
    }

    @Test func credentialsInTheAddressCountAsSent() {
        // Xtream query form.
        let query = StreamOrigin(
            url: "http://panel.example:8080/get.php?username=u&password=p&type=m3u_plus")
        #expect(LocalProxyError.authWasSent(
            origin: query, url: URL(string: query.url)!))
        // Xtream stream path form — and a credential-free
        // segment address under it still reads as auth,
        // because the origin's own address carried it.
        let path = StreamOrigin(
            url: "http://panel.example:8080/live/u/p/12345.m3u8")
        #expect(LocalProxyError.authWasSent(
            origin: path,
            url: URL(string: "http://panel.example:8080/hls/seg1.ts")!))
        // A public /live/ path is not an Xtream sign-in.
        let plain = StreamOrigin(
            url: "https://edge.example/live/hls/stream/index.m3u8")
        #expect(!LocalProxyError.authWasSent(
            origin: plain, url: URL(string: plain.url)!))
    }

    @Test func unauthorizedDistinguishesTheTwoCases() {
        let plain = StreamOrigin(url: "https://edge.example/a.m3u8")
        let noAuth = LocalProxyError.upstreamFailure(
            url: URL(string: plain.url)!, status: 401,
            origin: plain).errorDescription ?? ""
        #expect(noAuth.contains("doesn't carry"))
        #expect(!noAuth.contains("Check the sign-in"))
        let authed = StreamOrigin(
            url: "https://panel.example/a.m3u8", authorization: "Basic dTpw")
        let sent = LocalProxyError.upstreamFailure(
            url: URL(string: authed.url)!, status: 401,
            origin: authed).errorDescription ?? ""
        #expect(sent.contains("rejected the sign-in that was sent"))
        #expect(sent.contains("Check the sign-in in Settings"))
    }

    @Test func otherStatusesStayPlain() {
        let origin = StreamOrigin(url: "https://edge.example/a.m3u8")
        let text = LocalProxyError.upstreamFailure(
            url: URL(string: origin.url)!, status: 404,
            origin: origin).errorDescription ?? ""
        #expect(text == "The stream host (edge.example) answered HTTP 404.")
    }
}
