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
/// same-host redirect, and its Referer / User-Agent on EVERY
/// redirect (Dec 10, 2026 — the header-overrides / Pluto
/// pass: FAST playlists are redirect chains, a listing host
/// 302ing to a stitcher / DAI host, and URLSession's proposed
/// redirect request is not guaranteed to carry the headers
/// the original request was built with, so a header-gated
/// stream could lose exactly the headers that gate it at the
/// first hop). Referer / User-Agent are not credentials —
/// they are the identity the user configured for that
/// playlist — so they follow the chain cross-host;
/// Authorization never does. Stateless: it reads the headers
/// off `task.originalRequest`, so no secret is ever stored
/// here, and header values are never logged.
final class AuthRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.redirectedRequest(
            original: task.originalRequest, proposed: request))
    }

    /// The redirect request actually sent, decided purely
    /// so the tests pin it without a network: Xtream query
    /// preservation (same-host only), the original Referer /
    /// User-Agent re-applied on any hop, and Authorization
    /// restored same-host / stripped cross-host.
    nonisolated static func redirectedRequest(
        original: URLRequest?, proposed: URLRequest
    ) -> URLRequest {
        var redirected = proposed
        guard let original else { return redirected }
        // Xtream: a panel redirecting get.php (http → https, www, a
        // load balancer) often answers with a bare Location, and
        // URLSession follows it verbatim — the redirected request
        // has no query at all, so the panel gets a get.php with no
        // username/password and answers 403. Re-attach the original
        // query on a same-host redirect only (see XtreamURL).
        if let originalURL = original.url,
           let redirectURL = proposed.url,
           let preserved = XtreamURL.redirectPreservingQuery(original: originalURL, redirect: redirectURL) {
            redirected.url = preserved
        }
        // The headers the request was BUILT with — a manual
        // per-playlist override, a playlist-supplied pair, the
        // proxy's YouTube set, a fetch's default User-Agent —
        // ride every hop, whatever URLSession proposed. Only
        // headers the original actually carried are stamped;
        // nothing is invented here.
        for field in ["Referer", "User-Agent"] {
            if let value = original.value(forHTTPHeaderField: field), !value.isEmpty {
                redirected.setValue(value, forHTTPHeaderField: field)
            }
        }
        if let originalHost = original.url?.host?.lowercased(),
           proposed.url?.host?.lowercased() == originalHost,
           let auth = original.value(forHTTPHeaderField: "Authorization"),
           !auth.isEmpty {
            // Same host: the redirect is the same service under a
            // different scheme/path, so the credentials still
            // belong to it. URLSession dropped the header; put it
            // back.
            redirected.setValue(auth, forHTTPHeaderField: "Authorization")
        } else {
            // A different host never gets the credentials —
            // stripped explicitly, not merely trusted to
            // URLSession's own stripping (see the file header).
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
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

    /// Download to a temporary file through the same
    /// redirect-preserving session (Dec 10, 2026 jetsam:
    /// a playlist payload is a file, never whole Data
    /// beside a whole String). The caller moves the file
    /// before returning - URLSession deletes it after.
    static func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await session.download(for: request)
    }

    /// Fetch, retrying once when the answer is a Cloudflare block
    /// page. A Cloudflare 403 can be transient, and it can also be
    /// specific to this device/network — either way a single
    /// identical retry is what a normal IPTV app would do, and it
    /// costs nothing: the same request, same headers, no UA
    /// rotation (every User-Agent was blocked identically in the
    /// Dec 2026 VM test of riverman1212.trustissues.life), no
    /// proxy, no CAPTCHA workaround. Both attempts are logged to
    /// the proxy log (host + path only, via
    /// `ProxyLog.appendUpstream`), so the retry is visible in
    /// Settings → Tools → Proxy log. The final answer is returned,
    /// retried or not — callers still diagnose a 403 from it
    /// exactly as before. Only playlist fetches use this; EPG and
    /// proxy upstream fetches keep `data(for:)`.
    static func dataWithCloudflareRetry(for request: URLRequest) async throws -> (Data, URLResponse) {
        // NOTE: the first response body is named `firstData`, not
        // `data` — a local `data` would shadow this enum's static
        // `data(for:)` function, and the retry call below would
        // then try to call the `Data` value as a function
        // ("Cannot call value of non-function type 'Data'").
        let (firstData, response) = try await Self.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 403,
              let url = request.url,
              XtreamURL.isCloudflareBlockPage(firstData)
        else { return (firstData, response) }
        // First attempt hit the Cloudflare block page: log it and
        // retry the identical request once, after a short pause.
        ProxyLog.shared.appendUpstream(url: url, status: http.statusCode, bytes: firstData.count,
                                       note: "Cloudflare block page (403) — retrying once")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let retried: (Data, URLResponse)
        do {
            retried = try await Self.data(for: request)
        } catch {
            ProxyLog.shared.appendUpstream(url: url, status: nil, bytes: 0,
                                           note: "Cloudflare retry failed before answering")
            throw error
        }
        if let retriedHTTP = retried.1 as? HTTPURLResponse {
            let note = retriedHTTP.statusCode == 403 && XtreamURL.isCloudflareBlockPage(retried.0)
                ? "Cloudflare block page (403) again after retry"
                : "Cloudflare retry answered \(retriedHTTP.statusCode)"
            ProxyLog.shared.appendUpstream(url: url, status: retriedHTTP.statusCode, bytes: retried.0.count, note: note)
        }
        return retried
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

// MARK: - Streamed fetch (M11d)

/// One upstream response as a head plus body chunks —
/// the local proxy media relay's fetch. Delegate
/// chunks, not `URLSession.AsyncBytes`: byte-at-a-time
/// iteration in a Debug build can be slower than the
/// stream it is relaying, and the player would starve
/// on CPU instead of network. Flow control is real:
/// the task suspends when more than a few megabytes
/// are waiting for the socket and resumes as the
/// consumer drains them, so a fast host and a slow
/// player never buffer a film in memory.
final class AuthenticatedStream: @unchecked Sendable {
    let response: URLResponse
    let chunks: AsyncThrowingStream<Data, Error>
    private let delegate: StreamingFetchDelegate

    fileprivate init(response: URLResponse,
                     chunks: AsyncThrowingStream<Data, Error>,
                     delegate: StreamingFetchDelegate) {
        self.response = response
        self.chunks = chunks
        self.delegate = delegate
    }

    /// The consumer wrote this many bytes to its socket.
    func consumed(_ bytes: Int) { delegate.consumed(bytes) }

    /// The player went away: stop downloading.
    func cancel() { delegate.cancel() }
}

final class StreamingFetchDelegate: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?
    private var chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var pendingBytes = 0
    private var isSuspended = false
    private var finished = false

    /// Suspend above this, resume below the low mark:
    /// enough in flight to keep a socket fed, nowhere
    /// near a film.
    private static let highWaterBytes = 4 * 1024 * 1024
    private static let lowWaterBytes = 1 * 1024 * 1024

    func start(request: URLRequest) async throws -> AuthenticatedStream {
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            lock.lock()
            chunkContinuation = continuation
            lock.unlock()
        }
        let session = URLSession(configuration: .default,
                                 delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        lock.lock()
        self.session = session
        self.task = task
        lock.unlock()
        let response = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<URLResponse, Error>) in
            lock.lock()
            responseContinuation = continuation
            lock.unlock()
            task.resume()
        }
        return AuthenticatedStream(response: response, chunks: chunks,
                                   delegate: self)
    }

    func consumed(_ bytes: Int) {
        lock.lock()
        pendingBytes = max(0, pendingBytes - bytes)
        let shouldResume = isSuspended && pendingBytes < Self.lowWaterBytes
        if shouldResume { isSuspended = false }
        let task = task
        lock.unlock()
        if shouldResume { task?.resume() }
    }

    func cancel() {
        lock.lock()
        let task = task
        lock.unlock()
        task?.cancel()
    }

    // Redirects: the one rule, shared with the buffered
    // session (auth same-host only, Referer/User-Agent
    // every hop, Xtream query preserved).
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(AuthRedirectDelegate.redirectedRequest(
            original: task.originalRequest, proposed: request))
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        continuation?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        pendingBytes += data.count
        let shouldSuspend = !isSuspended && pendingBytes > Self.highWaterBytes
        if shouldSuspend { isSuspended = true }
        let continuation = chunkContinuation
        lock.unlock()
        continuation?.yield(data)
        if shouldSuspend { dataTask.suspend() }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let responseWaiter = responseContinuation
        responseContinuation = nil
        let chunks = chunkContinuation
        chunkContinuation = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        if let error {
            // Before the head, the error is the answer;
            // after it, the body ended early and the
            // consumer hears that from the stream.
            responseWaiter?.resume(throwing: error)
            chunks?.finish(throwing: error)
        } else {
            chunks?.finish()
        }
        session?.finishTasksAndInvalidate()
    }
}

extension AuthenticatedFetch {
    /// Open a streamed fetch: returns when the head
    /// lands, body still in flight.
    static func stream(for request: URLRequest) async throws -> AuthenticatedStream {
        try await StreamingFetchDelegate().start(request: request)
    }
}
