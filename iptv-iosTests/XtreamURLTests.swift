// XtreamURLTests.swift
//
// Transport advice after Eric's Dec 10, 2026 decision to
// allow HTTP streams (ATS arbitrary loads on both app
// targets — see the root Info.plist and docs/REBUILD.md).
// The ATS-refusal advice used to say the app had no
// cleartext exception and an http-only panel could not be
// fetched at all; with arbitrary loads in place that
// sentence is false, and a refusal reaching this code
// points at a stale build, not at the panel. Pinned here
// so the old claim cannot drift back in.

import Foundation
import Testing
@testable import iptv_ios

@MainActor
struct XtreamURLTests {

    @Test func atsRefusalAdviceNoLongerClaimsHttpCannotWork() {
        let url = URL(string: "http://panel.example:8080/get.php?username=u&password=p&type=m3u_plus")!
        let advice = XtreamURL.transportAdvice(
            for: URLError(.appTransportSecurityRequiresSecureConnection), url: url)
        #expect(advice.contains("panel.example:8080"))
        #expect(advice.contains("allows HTTP sources"))
        #expect(!advice.contains("no cleartext exception"))
        #expect(!advice.contains("cannot be fetched"))
        // Host only, never credentials — the file's rule.
        #expect(!advice.contains("password"))
        #expect(!advice.contains("username"))
    }

    @Test func tlsAdviceStillNamesTheCertificateProblem() {
        let url = URL(string: "https://panel.example/get.php")!
        let advice = XtreamURL.transportAdvice(
            for: URLError(.secureConnectionFailed), url: url)
        #expect(advice.contains("TLS error"))
        #expect(advice.contains("panel.example"))
    }
}
