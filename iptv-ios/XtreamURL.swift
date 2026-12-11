// XtreamURL.swift
//
// Xtream Codes / XStream panel URLs — `get.php` / `player_api.php`.
//
// An Xtream playlist URL is typically
// `http://host:port/get.php?username=…&password=…&type=m3u_plus&output=m3u8`
// (or `/player_api.php`), with the credentials in the *query string*,
// not in an Authorization header. The app used to treat such a URL as
// a plain M3U URL, which caused both errors Eric hit in Dec 2026:
//
// 1. 403 — the panel was asked for a playlist it could not serve:
//    - the user also filled in the separate Basic sign-in with the
//      same username/password, so the fetch sent *both* the query
//      credentials and an `Authorization: Basic …` header the panel
//      does not expect;
//    - a password containing `&`, `=`, `+` or `%` was sent verbatim
//      in the query, so the panel read a truncated password;
//    - the panel redirects `get.php` (http → https, www, a load
//      balancer) with a bare `Location`, and URLSession follows it
//      verbatim — the redirected request has no query at all, so the
//      panel gets a `get.php` with no username/password and answers
//      403.
// 2. TLS error — the panel's https address serves a self-signed,
//    expired, or wrong-host certificate, or an old TLS version iOS
//    no longer accepts; the fetch failed with a bare
//    "A TLS error caused the secure connection to fail" naming
//    nothing. (A cleartext http:// panel is NOT this case: the
//    app allows HTTP sources — ATS arbitrary loads, Eric's
//    decision Dec 10, 2026, see the root Info.plist and
//    docs/REBUILD.md — so an http-only panel fetches as-is.
//    An ATS refusal reaching `transportAdvice` now means the
//    running build predates that setting, and the advice says
//    so instead of blaming the panel.)
//
// 3. A bare server address — `https://panel.example.com` with no
//    path — is not a playlist at all. Fetching it returns the
//    panel's landing page (or 403), not #EXTM3U. With a stored
//    username/password the app builds the playlist URL from it
//    instead: `<server>/get.php?username=…&password=…&type=m3u_plus&output=m3u8`
//    (see `isBareServer` / `playlistURL(fromBareServer:)`).
//
// 4. A 403 can come from Cloudflare, not the panel: Cloudflare
//    can answer 403 with a "Website Access Blocked" page before
//    the panel sees the request, so the credentials are never
//    evaluated. Verified Dec 2026 for
//    riverman1212.trustissues.life (see `cloudflareBlockDetail`):
//    from one network — a VM whose egress IP is itself a
//    Cloudflare address — the bare root and get.php alike
//    answered 403 with that page, whatever the User-Agent, path,
//    or protocol. But the same panel works in other IPTV apps on
//    Eric's phone, so the block is specific to the
//    device/network making the request, not proof the panel is
//    down for everyone. The app detects that page in the response
//    body and says so, instead of blaming the password — and
//    instead of claiming the panel is unreachable for everyone.
//
// What this file does, and does not do:
// - Recognises `get.php` / `player_api.php` URLs, keeps their query
//   intact (re-encoded through URLQueryItem, so special characters
//   in the password survive), and does *not* add a Basic header
//   when the credentials are already in the query.
// - Recognises a bare Xtream server address and, when a Basic
//   sign-in is supplied, builds the `get.php` playlist URL from
//   it — no Basic header is sent, the credentials travel in the
//   constructed query. With no sign-in, a bare server address
//   cannot be fetched as a playlist (see
//   `PlaylistValidationError.bareXtreamServerNeedsSignIn`).
// - `player_api.php` is an API endpoint returning JSON, not a
//   playlist — validation rejects it plainly and points at the
//   `get.php` URL instead. Full Xtream API support (parsing the
//   JSON channel lists) is not built here.
// - Error advice names the host (never the full URL, never a
//   password — query values are never logged or shown) and says
//   what to do next. An invalid certificate is never silently
//   accepted: it is named as the cause.

import Foundation

enum XtreamURL {

    /// User-Agent for Xtream panel fetches. Panels commonly reject
    /// unknown or custom User-Agents; a stock Safari UA is the most
    /// compatible. Plain (non-Xtream) playlists keep "IPTV-iOS/1.0"
    /// — header-gated channels rely on their own per-channel UA.
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// True for an Xtream panel URL: the last path component is
    /// `get.php` or `player_api.php`.
    static func isXtream(_ url: URL) -> Bool {
        let last = url.lastPathComponent.lowercased()
        return last == "get.php" || last == "player_api.php"
    }

    /// True for the Xtream API endpoint, which returns JSON, not a
    /// playlist — it can never validate as #EXTM3U.
    static func isPlayerAPI(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased() == "player_api.php"
    }

    /// True for a bare Xtream server address: a host with no path
    /// (or just "/") and no query — e.g.
    /// `https://riverman1212.trustissues.life`. It is not a
    /// playlist: fetching it returns the panel's landing page (or
    /// 403), not #EXTM3U. A URL with any other path (including a
    /// sub-path) is not treated as bare — only the server root
    /// gets the `get.php` construction below.
    static func isBareServer(_ url: URL) -> Bool {
        guard url.host != nil, !isXtream(url) else { return false }
        let path = url.path
        guard path.isEmpty || path == "/" else { return false }
        return queryItems(url).isEmpty
    }

    /// The username/password carried by a Basic Authorization
    /// header ("Basic base64(username:password)"), split on the
    /// first colon so a colon in the password survives. Nil when
    /// the header is not a Basic header or does not decode — a
    /// Bearer token is not an Xtream username/password.
    static func basicCredentials(from authorization: String?) -> (username: String, password: String)? {
        guard let authorization,
              authorization.hasPrefix("Basic ") else { return nil }
        let encoded = authorization.dropFirst("Basic ".count)
        guard let data = Data(base64Encoded: String(encoded)),
              let credentials = String(data: data, encoding: .utf8),
              let colon = credentials.firstIndex(of: ":") else { return nil }
        let username = String(credentials[..<colon])
        let password = String(credentials[credentials.index(after: colon)...])
        guard !username.isEmpty, !password.isEmpty else { return nil }
        return (username, password)
    }

    /// The playlist URL for a bare Xtream server address:
    /// `<server>/get.php?username=…&password=…&type=m3u_plus&output=m3u8`.
    /// The query is built through URLQueryItem, so special
    /// characters in the password survive. Scheme, host and port
    /// come from the server URL unchanged. Nil when the URL is
    /// not a bare server address.
    static func playlistURL(fromBareServer url: URL, username: String, password: String) -> URL? {
        guard isBareServer(url),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.path = "/get.php"
        components.queryItems = [
            URLQueryItem(name: "username", value: username),
            URLQueryItem(name: "password", value: password),
            URLQueryItem(name: "type", value: "m3u_plus"),
            URLQueryItem(name: "output", value: "m3u8"),
        ]
        return components.url
    }

    /// The URL's query items, or [] when it has none.
    static func queryItems(_ url: URL) -> [URLQueryItem] {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }

    /// True when the URL itself carries an Xtream username *and*
    /// password in its query string.
    static func hasQueryCredentials(_ url: URL) -> Bool {
        let items = queryItems(url)
        let hasUser = items.contains {
            $0.name.lowercased() == "username" && !($0.value?.isEmpty ?? true)
        }
        let hasPass = items.contains {
            $0.name.lowercased() == "password" && !($0.value?.isEmpty ?? true)
        }
        return hasUser && hasPass
    }

    /// A synced Xtream definition arrives with its
    /// password removed (SetupSyncV2 — secrets never
    /// enter iCloud key-value storage): the query keeps
    /// the username, and this puts the Keychain secret
    /// back at fetch time, the one place it may exist.
    /// Only panel endpoints (get.php / player_api.php /
    /// xmltv.php) whose query names a username and no
    /// password are completed, and only from a Basic
    /// sign-in — an address that already carries its
    /// credentials, or any other host's URL, is returned
    /// exactly as configured.
    static func completingQueryCredentials(_ url: URL, authorization: String?) -> URL {
        let last = url.lastPathComponent.lowercased()
        guard ["get.php", "player_api.php", "xmltv.php"].contains(last),
              let credentials = basicCredentials(from: authorization),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        var items = components.queryItems ?? []
        let hasUser = items.contains {
            $0.name.lowercased() == "username" && !($0.value?.isEmpty ?? true)
        }
        let hasPass = items.contains {
            $0.name.lowercased() == "password" && !($0.value?.isEmpty ?? true)
        }
        guard hasUser, !hasPass else { return url }
        items.removeAll { $0.name.lowercased() == "password" }
        items.append(URLQueryItem(name: "password", value: credentials.password))
        components.queryItems = items
        return components.url ?? url
    }

    /// The guide address an Xtream playlist implies
    /// (Dec 10, 2026, Eric: "we also don't seem to ever go
    /// and fetch the EPG data" - he was right: nothing in
    /// v2 ever derived one, the add form never asked, and
    /// the guide phase skips a playlist with no guide URL,
    /// so Riverman's EPG had no address to fetch and every
    /// row said Unknown forever. Samples worked because
    /// the catalogue carries their guide URLs). A get.php
    /// playlist's panel serves xmltv.php beside it, same
    /// sign-in; a bare server with a username implies the
    /// same. Credentials ride only as the playlist address
    /// itself already carries them - a password in its
    /// query copies across (sync sanitises both), a
    /// Keychain sign-in stays in the Keychain and
    /// completingQueryCredentials puts it back at fetch
    /// time. Never logged, like every address here.
    static func derivedGuideURL(
        playlistURL: String, authUsername: String = ""
    ) -> String? {
        guard let url = URL(string: playlistURL.trimmingCharacters(
                in: .whitespacesAndNewlines)),
              url.host != nil,
              var components = URLComponents(
                url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first {
                $0.name.lowercased() == name && !($0.value?.isEmpty ?? true)
            }?.value
        }
        let last = url.lastPathComponent.lowercased()
        if last == "get.php" || last == "player_api.php" {
            components.path = String(components.path.dropLast(last.count))
                + "xmltv.php"
        } else if isBareServer(url) {
            components.path = "/xmltv.php"
        } else {
            return nil
        }
        guard let username = value("username")
                ?? (authUsername.isEmpty ? nil : authUsername)
        else { return nil }
        var query = [URLQueryItem(name: "username", value: username)]
        if let password = value("password") {
            query.append(URLQueryItem(name: "password", value: password))
        }
        components.queryItems = query
        return components.url?.absoluteString
    }

    /// `host` or `host:port` — the only part of a URL that ever goes
    /// into a log or an error message.
    static func hostDescription(_ url: URL) -> String {
        guard let host = url.host, !host.isEmpty else { return "?" }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    /// `scheme://host[:port]/path` — never the query, so no password
    /// can leak into a log or an error message.
    static func safeDescription(_ url: URL) -> String {
        "\(url.scheme ?? "https")://\(hostDescription(url))\(url.path)"
    }

    /// Build the playlist request for a URL string.
    ///
    /// - The query is re-encoded through URLQueryItem, so a password
    ///   containing `&`, `=`, `+` or `%` does not split the query —
    ///   a raw `URL(string:)` keeps those characters verbatim and
    ///   the panel reads a truncated password and answers 403.
    /// - For an Xtream URL that already carries its credentials in
    ///   the query, no `Authorization` header is added: the panel
    ///   authenticates from the query, and a second, Basic header
    ///   for the same credentials is not expected by it.
    /// - Returns nil when the string is not an http(s) URL.
    static func request(urlString: String, authorization: String?, timeout: TimeInterval) -> URLRequest? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let url = components.url
        else { return nil }
        // Round-trip the query through URLQueryItem: values are
        // percent-encoded on the way out, so `&` / `=` / `+` inside
        // a password stay inside that one value.
        if let items = components.queryItems, !items.isEmpty {
            components.queryItems = items
        }
        guard let encodedURL = components.url else { return nil }
        var request = URLRequest(
            url: completingQueryCredentials(encodedURL, authorization: authorization),
            timeoutInterval: timeout)
        // A bare Xtream server address is not a playlist: with a
        // Basic sign-in, build the get.php playlist URL from it
        // and send no Authorization header — the credentials
        // travel in the constructed query, as the panel expects.
        // With no usable Basic sign-in the bare URL is returned
        // as-is; the callers (M3UValidator / PlaylistLoader)
        // reject a bare server address before fetching it, so
        // this path is only reached by a caller that does not
        // make that check.
        if isBareServer(url),
           let credentials = basicCredentials(from: authorization),
           let playlistURL = playlistURL(fromBareServer: url, username: credentials.username, password: credentials.password) {
            var bareRequest = URLRequest(url: playlistURL, timeoutInterval: timeout)
            bareRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            return bareRequest
        }
        if isXtream(url) {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if hasQueryCredentials(url) { return request }
        } else {
            request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        }
        if let authorization, !authorization.isEmpty {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// A same-host redirect that drops the query: panels redirect
    /// `get.php` (http → https, www, a load balancer) with a bare
    /// `Location`, and URLSession follows it verbatim, so the panel
    /// gets a `get.php` with no username/password and answers 403.
    /// Re-attach the original query on a same-host redirect only —
    /// never to a different host (that would forward the password
    /// to a host the user never configured).
    static func redirectPreservingQuery(original: URL, redirect: URL) -> URL? {
        guard isXtream(original), hasQueryCredentials(original),
              original.host?.lowercased() == redirect.host?.lowercased(),
              queryItems(redirect).isEmpty,
              var components = URLComponents(url: redirect, resolvingAgainstBaseURL: false)
        else { return nil }
        components.queryItems = queryItems(original)
        return components.url
    }

    /// Plain-language advice for a transport failure, naming the
    /// host (never credentials) and what to do next.
    static func transportAdvice(for error: Error, url: URL) -> String {
        let host = hostDescription(url)
        guard let code = (error as? URLError)?.code else {
            return error.localizedDescription
        }
        switch code {
        case .appTransportSecurityRequiresSecureConnection:
            return "The system refused the http:// connection to \(host) as insecure, even though this app allows HTTP sources. That points at the build, not the panel — reinstall the current version and try again. If it repeats, the panel's https:// address is the workaround."
        case .secureConnectionFailed:
            return "The secure connection to \(host) failed (TLS error). The panel may serve a self-signed or expired certificate, or an old TLS version iOS no longer accepts. Check the panel's certificate in a browser — the app will not accept an invalid certificate."
        case .serverCertificateUntrusted:
            return "The certificate for \(host) could not be verified (self-signed, expired, or issued for a different host). Check the panel's certificate in a browser — the app will not accept an invalid certificate."
        case .serverCertificateHasBadDate, .serverCertificateNotYetValid:
            return "The certificate for \(host) is expired or not yet valid. Check the panel's certificate in a browser — the app will not accept an invalid certificate."
        case .clientCertificateRejected:
            return "The panel at \(host) rejected the connection's client certificate. Check the panel's setup in a browser."
        case .timedOut:
            return "The connection to \(host) timed out. Check the panel is up and the port in the URL is right."
        case .cannotFindHost:
            return "The host \(host) could not be found (DNS). Check the host name in the URL."
        case .cannotConnectToHost:
            return "Could not connect to \(host). Check the host and port in the URL and that the panel is up."
        case .notConnectedToInternet:
            return "No internet connection. Check the connection and try again."
        default:
            return error.localizedDescription
        }
    }

    /// Plain-language detail for a non-200 answer, naming the host
    /// (never credentials) and what to do next. `authSent` is
    /// whether an Authorization header was actually sent on the
    /// request; `redirectedTo` is the host the request ended up on
    /// when it differs from the host that was asked for.
    /// `constructedFromBareServer` is true when `url` is a get.php
    /// URL the app itself built from a bare server address plus
    /// the saved Basic sign-in — the user never typed that URL,
    /// so the advice must not tell them to check "the username
    /// and password in the playlist URL itself" or the `type` /
    /// `output` parameters "still in the URL": both were set by
    /// the app, and the only thing they can check is the saved
    /// sign-in in the playlist's detail sheet.
    static func statusDetail(code: Int, url: URL, authSent: Bool, redirectedTo: String?, constructedFromBareServer: Bool = false) -> String {
        let host = hostDescription(url)
        if code == 403 {
            if isBareServer(url) {
                return "That is an Xtream server address, not a playlist — the bare address alone cannot be fetched. Add the username and password in the playlist's sign-in and the app will fetch get.php from this server with them."
            }
            if let other = redirectedTo {
                return "The request was redirected to \(other), a different host from \(host), so the sign-in was not sent there — the app never forwards credentials to a host you did not configure. That host answered 403. Use the direct URL for \(other), or check its sign-in."
            }
            if constructedFromBareServer {
                return "The app built the Xtream playlist address from your server address and the username and password saved in the playlist's sign-in — get.php on \(host) — and the panel still answered 403. Check the saved username and password in the playlist's detail sheet (not the address — the address has no username or password in it), and that the panel account is active. The `type` and `output` values are set by the app, not by you."
            }
            if hasQueryCredentials(url) {
                return "The Xtream URL for \(host) carries its username and password in the address, and the panel still answered 403. Check the username and password in the playlist URL itself, that the panel account is active, and that the `type` and `output` parameters are still in the URL."
            }
            if authSent {
                return "The sign-in was sent to \(host) but the panel still answered 403 — the username or password may be wrong for this panel, or the panel may have blocked this device or IP. Check the sign-in in the playlist's detail sheet."
            }
            return "No sign-in was sent to \(host) and the panel answered 403. Add the username and password in the playlist's detail sheet."
        }
        if code == 401 {
            return "The panel at \(host) answered 401 — it needs a sign-in. Add the username and password in the playlist's detail sheet."
        }
        return "The server at \(host) answered with status \(code) instead of 200."
    }

    /// True when `data` is a Cloudflare "Website Access Blocked"
    /// page: the first 8 KB contain both "website access blocked"
    /// and "cloudflare". Detection only — it says nothing about
    /// *who* is blocked. The same page is what a block specific
    /// to this device/network looks like, and the panel may still
    /// answer fine from another network or app.
    static func isCloudflareBlockPage(_ data: Data) -> Bool {
        guard data.count > 0,
              let head = String(data: data.prefix(8192), encoding: .utf8)?.lowercased()
        else { return false }
        return head.contains("website access blocked") && head.contains("cloudflare")
    }

    /// A Cloudflare block page in the response body, if the server
    /// answered with one — Cloudflare issues the 403 itself, before
    /// the panel ever sees the request, so the credentials are
    /// never evaluated and no password or `type`/`output` change
    /// can fix it. Verified Dec 2026 against
    /// riverman1212.trustissues.life: from one network the bare
    /// root and a get.php request both return the identical
    /// Cloudflare "Website Access Blocked" page ("Cloudflare has
    /// restricted access to this website due to Terms of Service
    /// violations. The affected zone is trustissues.life"), even
    /// with a stock Safari iPhone User-Agent — and the same panel
    /// works in other IPTV apps on Eric's phone. So the detail
    /// says the block hit *this* request from *this*
    /// device/network, and that the panel may still work from
    /// another network or app — never that it is unreachable for
    /// everyone. Returns nil when the body is not a Cloudflare
    /// block page. Only the host is named; the body is never shown
    /// or logged.
    static func cloudflareBlockDetail(host: String, data: Data) -> String? {
        guard isCloudflareBlockPage(data) else { return nil }
        return "Cloudflare blocked this request to \(host) from this device/network before the panel ever saw it — the page says Cloudflare restricted the site due to Terms of Service violations. The username and password were never checked, so re-entering them cannot fix this. This does not mean the panel is down for everyone: it may still work from another network or app. Try the same address in Safari on this phone, and try a different network (Wi-Fi vs cellular) — if Safari loads it, the block is specific to this device/network, not the panel."
    }
}
