// PlaybackDiagnosticsV2Tests.swift
//
// Milestone 7 of the rebuild (docs/REBUILD.md B.5):
// the shared failure text. Pins the chain walk and
// the two branches a misread once broke in v1: the
// -16848 (proxy 502) line, which must match the
// NSOSStatusErrorDomain form AVPlayer actually
// delivers, and the -1008 line, which must stay
// generic and never blame the play session.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct PlaybackDiagnosticsV2Tests {

    /// NSURLErrorDomain -1008 wrapping
    /// NSOSStatusErrorDomain -16848 — the chain Eric's
    /// diagnostics pastes actually carry.
    private func proxyChainError() -> NSError {
        let underlying = NSError(domain: "NSOSStatusErrorDomain", code: -16848)
        return NSError(
            domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable,
            userInfo: [NSUnderlyingErrorKey: underlying])
    }

    @Test func errorChainWalksUnderlyingErrorsInOrder() {
        let (chain, _) = PlaybackFailureTextV2.errorChain(proxyChainError(), currentPlayURL: nil)
        #expect(chain == "NSURLErrorDomain -1008 → NSOSStatusErrorDomain -16848")
    }

    @Test func failingURLFallsBackToThePlayURL() {
        let playURL = URL(string: "http://127.0.0.1:8080/play/ABC")!
        let (_, failing) = PlaybackFailureTextV2.errorChain(nil, currentPlayURL: playURL)
        #expect(failing == "http://127.0.0.1:8080/play/ABC")
    }

    @Test func minus16848ReadsAsProxyServerError() {
        let text = PlaybackFailureTextV2.describe(
            proxyChainError(), subject: .live, failedHost: "edge.example")
        #expect(text.contains("HTTP 502"))
        #expect(text.contains("for edge.example"))
        #expect(text.contains("stream host"))
        let filmText = PlaybackFailureTextV2.describe(
            proxyChainError(), subject: .film, failedHost: nil)
        #expect(filmText.contains("HTTP 502"))
        #expect(filmText.contains("file host"))
    }

    @Test func plainResourceUnavailableStaysGeneric() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable)
        let text = PlaybackFailureTextV2.describe(error, subject: .live, failedHost: nil)
        #expect(text.contains("couldn't load this stream through the local proxy"))
        #expect(!text.contains("session had ended"))
    }

    @Test func timedOutNamesTheHostKind() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(PlaybackFailureTextV2.describe(error, subject: .live, failedHost: nil)
            .contains("The stream host took too long"))
        #expect(PlaybackFailureTextV2.describe(error, subject: .film, failedHost: nil)
            .contains("The file host took too long"))
    }

    @Test func terminalErrorWinsOverADeadPlayer() {
        // Eric's Apple TV blank screen (Dec 10 2026): a
        // failed item stayed on screen because the view
        // checked the player before the error.
        #expect(AvPlayerSurfaceV2.decide(
            errorMessage: "This channel couldn't play.", hasPlayer: true) == .error)
        #expect(AvPlayerSurfaceV2.decide(
            errorMessage: "This channel couldn't play.", hasPlayer: false) == .error)
        #expect(AvPlayerSurfaceV2.decide(errorMessage: nil, hasPlayer: true) == .player)
        #expect(AvPlayerSurfaceV2.decide(errorMessage: nil, hasPlayer: false) == .loading)
    }

    @Test func failureSummaryCarriesChainAndLastProxyLines() {
        var record = PlayDiagnostic(
            channelName: "ABC", sessionId: "S1", startedAt: Date())
        record.errorChain = "NSURLErrorDomain -1008 → NSOSStatusErrorDomain -16848"
        record.proxyLog = (0..<8).map { index in
            ProxyLogEntry(
                time: Date(), method: "GET", host: "edge.example",
                path: "/seg\(index).ts", status: index == 7 ? 403 : 200,
                bytes: 100, note: "")
        }
        let summary = record.failureSummary
        #expect(summary.contains("Player error: NSURLErrorDomain -1008"))
        #expect(summary.contains("last 6 of 8"))
        #expect(summary.contains("/seg7.ts → 403"))
        #expect(!summary.contains("/seg0.ts"))

        // No proxy requests is itself the diagnosis, and
        // the summary says so instead of going blank.
        let untouched = PlayDiagnostic(
            channelName: "ABC", sessionId: "", startedAt: Date())
        #expect(untouched.failureSummary.contains("no requests recorded"))
    }
}
