// AuthenticatedFetch.swift
//
// One shared URLSession for every request that may carry an
// `Authorization` header — playlist fetches, validation, EPG, and
// the local proxy's upstream fetches.
//
// Why this exists (2026-12-06): username/password (Basic) auth was
// throwing 403s even with the right password. The header itself is
// built correctly — "Basic " + base64(username + ":" + password),
// per RFC 7617 — and the proxy sends it on every fetch. The defect
// is redirects: `URLSession.shared.data(for:)` follows redirects
// with no delegate, and URLSession strips the `Authorization`
// header when it follows a redirect. IPTV panels commonly redirect
// (http → https, www, a load balancer / edge host), so the request
// that reaches the host that answers arrives unauthenticated and
// that host answers 403 — which reads as "wrong password" when the
// password was never sent to it.
//
// The delegate below re-adds the original request's Authorization
// header on a redirect only when the redirect stays on the same
// host (scheme or port may change). It also re-attaches an Xtream
// get.php query on a same-host redirect that drops it (see
// XtreamURL.redirectPreservingQuery) — a bare Location would
// otherwise strip the username/password from the query and the
// panel would answer 403. A redirect to a *different*
// host deliberately does not get the credentials forwarded —
// sending a password to a host the user never configured would be
// a credential leak — and the caller can see that happened from
// the final response URL differing from the request URL, so a 403
// there is diagnosable instead of silent. (See
// `AuthenticatedFetch.redirectedCrossHost`.)

import Foundation

/// Re-adds the original request's Authorization header on a
/// same-host redirect. Stateless: it reads the header off
/// `task.originalRequest`, so no secret is ever stored here, and
/// the header value is never logged.
final class AuthRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        // Xtream: a panel redirecting get.php (http → https, www, a
        // load balancer) often answers with a bare Location, and
        // URLSession follows it verbatim — the redirected request
        // has no query at all, so the panel gets a get.php with no
        // username/password and answers 403. Re-attach the original
        // query on a same-host redirect only (see XtreamURL).
        if let originalURL = task.originalRequest?.url,
           let redirectURL = request.url,
           let preserved = XtreamURL.redirectPreservingQuery(original: originalURL, redirect: redirectURL) {
            redirected.url = preserved
        }
        if let original = task.originalRequest,
           let originalHost = original.url?.host?.lowercased(),
           request.url?.host?.lowercased() == originalHost,
           let auth = original.value(forHTTPHeaderField: "Authorization"),
           !auth.isEmpty {
            // Same host: the redirect is the same service under a
            // different scheme/path, so the credentials still
            // belong to it. URLSession dropped the header; put it
            // back. (A different host keeps the stripped request —
            // see the file header.)
            redirected.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }
}

enum AuthenticatedFetch {
    private static let delegate = AuthRedirectDelegate()

    /// The session every authenticated fetch uses. `URLSession.shared`
    /// must not be used for these requests: with no delegate it
    /// strips Authorization on redirect (see the file header).
    static let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)

    /// Fetch with the redirect-preserving session. Identical to
    /// `URLSession.shared.data(for:)` otherwise.
    static func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    /// The host a request was redirected to, when it differs from
    /// the host that was asked for — i.e. the case where the
    /// Authorization header was deliberately *not* forwarded.
    /// Nil when there was no redirect, or the redirect stayed on
    /// the same host. Callers use this to explain a 403 plainly
    /// instead of blaming the password.
    static func redirectedCrossHost(request: URLRequest, response: URLResponse) -> String? {
        guard let askedHost = request.url?.host?.lowercased(),
              let finalHost = (response as? HTTPURLResponse)?.url?.host?.lowercased(),
              finalHost != askedHost
        else { return nil }
        return finalHost
    }
}
