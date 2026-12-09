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
}
