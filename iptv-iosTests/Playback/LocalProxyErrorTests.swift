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
        // The copy moved on from "username/password were
        // rejected... Check the sign-in in Settings" when
        // connection limits turned out to be the common
        // panel 403: a sign-in that was sent is still
        // named as the first suspect, the limit and the
        // just-closed stream are explained, and the retry
        // advice is there. Pinned at that specificity, not
        // loosened to "mentions 403".
        #expect(text.contains("HTTP 403"))
        #expect(text.contains("the sign-in was rejected"))
        #expect(text.contains("at its connection limit"))
        #expect(text.contains("a just-closed stream can count for a minute"))
        #expect(text.contains("a redirect dropped the sign-in"))
        #expect(text.contains("wait a moment and retry"))
        #expect(!text.contains("No sign-in was involved"))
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

// MARK: - Streamed relay head (M11d, the MP4 timeout)

/// Eric's TV screenshots: AVPlayer's `Range: bytes=0-1`
/// probe answered 206, then silence until -1001 — the
/// relay was buffering the whole-file request behind it.
/// The head was never wrong, and these pin that it stays
/// exactly what AVFoundation needs while the body now
/// streams behind it.
@Suite("Proxy streamed relay head")
struct ProxyStreamedRelayHeadTests {
    @Test("The MP4 probe answer: 206, type, length, range, accept-ranges")
    func mp4ProbeHead() {
        // The real Pawnshop numbers (probed Dec 10 2026):
        // 88,687,079 bytes, video/mp4, faststart moov.
        let head = ProxyHTTPResponse.head(
            status: 206, contentType: "video/mp4", contentLength: 2,
            extraHeaders: ["Accept-Ranges": "bytes",
                           "Content-Range": "bytes 0-1/88687079"])
        #expect(head.hasPrefix("HTTP/1.1 206 Partial Content\r\n"))
        #expect(head.contains("Content-Type: video/mp4\r\n"))
        #expect(head.contains("Content-Length: 2\r\n"))
        #expect(head.contains("Content-Range: bytes 0-1/88687079\r\n"))
        #expect(head.contains("Accept-Ranges: bytes\r\n"))
        #expect(head.hasSuffix("\r\n\r\n"))
    }

    @Test("A whole-file range declares its length up front")
    func wholeFileHead() {
        let head = ProxyHTTPResponse.head(
            status: 206, contentType: "video/mp4",
            contentLength: 88_687_079,
            extraHeaders: ["Accept-Ranges": "bytes",
                           "Content-Range": "bytes 0-88687078/88687079"])
        #expect(head.contains("Content-Length: 88687079\r\n"))
    }

    @Test("No declared length means close-delimited, never a guessed number")
    func undeclaredLength() {
        let head = ProxyHTTPResponse.head(
            status: 200, contentType: "video/mp2t", contentLength: nil)
        #expect(!head.contains("Content-Length"))
        #expect(head.contains("Connection: close\r\n"))
    }

    @Test("Header order is stable, not a dictionary's mood")
    func stableOrder() {
        let a = ProxyHTTPResponse.head(
            status: 200, contentType: "video/mp4", contentLength: 1,
            extraHeaders: ["ETag": "\"x\"", "Accept-Ranges": "bytes"])
        let b = ProxyHTTPResponse.head(
            status: 200, contentType: "video/mp4", contentLength: 1,
            extraHeaders: ["Accept-Ranges": "bytes", "ETag": "\"x\""])
        #expect(a == b)
    }
}
