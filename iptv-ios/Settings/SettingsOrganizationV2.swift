// SettingsOrganizationV2.swift
//
// The Settings information architecture — M11d of the
// rebuild (docs/REBUILD.md B.7), Eric's Dec 10, 2026
// call: Settings was "1 long disorganized list of
// options" on the iPhone, and the TV tab was accreting
// the same shape slice by slice. Both platforms now open
// to the SAME five sections, each its own screen, with
// sub-screens wherever a section would otherwise become
// another long scroll (hidden rails, watch providers,
// one source's detail):
//
//   Sources  — the sources themselves: one row per
//              playlist / On Demand source with its
//              status at a glance, one detail screen
//              per source, Add source, samples.
//   Profile  — who's watching and what that profile
//              shows: Guide and On Demand defaults,
//              hidden rails, film details, watch
//              providers, recently watched.
//   Playback — how streams play: the automatic engine
//              routing, VPN state, the proxy log.
//   Data     — config import / export, iCloud sync,
//              the TMDB key and cache, storage.
//   About    — version / build / milestone, what this
//              device keeps of its own.
//
// The inventory below is the contract that nothing was
// lost in the move: every setting and action the old
// one-list iPhone Settings (and the M11a–c TV tab) had
// appears exactly once, with the section it now lives
// in and the platforms that have the surface for it.
// The tests pin uniqueness and coverage, so a future
// section shuffle has to say where each item went
// rather than dropping one quietly. Presentation is
// each platform's own (an iPhone navigation list, a
// focus-friendly TV list); the organization, the names
// and the status wording are shared, here.
//
// Shared sources, not iptv-tv/, for the usual reason:
// the iOS test target pins it.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Foundation

/// The five top-level Settings sections, in the order
/// both platforms show them: everyday first (the
/// sources are why anyone opens Settings), About last.
enum SettingsAreaV2: String, CaseIterable, Identifiable, Sendable {
    case sources
    case profile
    case playback
    case data
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sources: return "Sources"
        case .profile: return "Profile"
        case .playback: return "Playback"
        case .data: return "Data"
        case .about: return "About"
        }
    }

    /// One SF Symbol per section, the same on both
    /// platforms so the two Settings roots read as the
    /// same screen at two sizes.
    var systemImage: String {
        switch self {
        case .sources: return "antenna.radiowaves.left.and.right"
        case .profile: return "person.crop.circle"
        case .playback: return "play.rectangle"
        case .data: return "externaldrive"
        case .about: return "info.circle"
        }
    }
}

/// Which platforms have the surface for one Settings
/// item. `iOSOnly` is never a silent omission: each one
/// is a recorded cut (imported videos and the TMDB
/// rails have no TV surface yet, M11c; a config FILE
/// needs a Files app the TV does not have — the URL
/// import is the TV's path, and the iPhone has it too).
enum SettingsPlatformsV2: Sendable {
    case both
    case iOSOnly
}

/// One inventoried Settings item: a stable id, the
/// section it lives in, and the sub-screen inside that
/// section (nil when it sits on the section screen
/// itself). The views do not render FROM this list —
/// each platform's screens are hand-shaped — but the
/// list is the checklist the screens were built
/// against, and the tests keep it complete and
/// duplicate-free.
struct SettingsItemV2: Equatable, Sendable {
    var id: String
    var area: SettingsAreaV2
    var subScreen: String?
    var platforms: SettingsPlatformsV2
}

enum SettingsOrganizationV2 {

    /// Every setting / action, old list to new home.
    /// The old iPhone order is preserved in the comments
    /// so the mapping can be audited against it.
    nonisolated static let inventory: [SettingsItemV2] = [
        // Old: "On Demand sources" (+ All on/off, import/
        // export rows), "M3U playlists", "Archive
        // collections", "API sources", "Other sources",
        // "Missing titles / Not imported yet", "Live TV
        // playlists", "Sample sources", the playlist
        // detail sheet, "YouTube & Vimeo".
        SettingsItemV2(id: "livePlaylists", area: .sources, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "onDemandPlaylists", area: .sources, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "archiveAndApiSources", area: .sources, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "allSourcesOnOff", area: .sources, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "addSource", area: .sources, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "missingTitles", area: .sources, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "notImportedKnownSources", area: .sources, subScreen: "Not imported yet", platforms: .both),
        SettingsItemV2(id: "sampleSources", area: .sources, subScreen: "Sample sources", platforms: .both),
        SettingsItemV2(id: "playlistDetail", area: .sources, subScreen: "Source detail", platforms: .both),
        SettingsItemV2(id: "playlistSignIn", area: .sources, subScreen: "Source detail", platforms: .both),
        SettingsItemV2(id: "playlistRequestHeaders", area: .sources, subScreen: "Source detail", platforms: .both),
        SettingsItemV2(id: "playlistVpnOnly", area: .sources, subScreen: "Source detail", platforms: .both),
        SettingsItemV2(id: "onDemandSourceDetail", area: .sources, subScreen: "Source detail", platforms: .both),
        // YouTube & Vimeo is content the user added, not a
        // preference — it manages like a source, so it
        // lives with the sources. iPhone only: the TV has
        // no imported-video player (M11c's recorded cut).
        SettingsItemV2(id: "importedVideos", area: .sources, subScreen: "YouTube & Vimeo", platforms: .iOSOnly),

        // Old: "Profile", "Guide", "On Demand" toggles,
        // "Genre rails", "Decade rails", "TMDB lists",
        // "Film details", "Watch providers", "Recently
        // Watched". Local only had a stored setting and a
        // filter clause but NO control anywhere; it gains
        // one here, on both platforms, so a stored value
        // can always be undone.
        SettingsItemV2(id: "profileSwitching", area: .profile, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "profileAddRenameDelete", area: .profile, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "guideFavoritesOnly", area: .profile, subScreen: "Guide", platforms: .both),
        SettingsItemV2(id: "guideOnlyGuideData", area: .profile, subScreen: "Guide", platforms: .both),
        SettingsItemV2(id: "adultVisible", area: .profile, subScreen: "Guide", platforms: .both),
        SettingsItemV2(id: "hideAdultInRecentlyWatched", area: .profile, subScreen: "Guide", platforms: .both),
        SettingsItemV2(id: "guideCountry", area: .profile, subScreen: "Guide", platforms: .both),
        SettingsItemV2(id: "hideUnplayableTitles", area: .profile, subScreen: "On Demand", platforms: .both),
        SettingsItemV2(id: "hideWebmOnly", area: .profile, subScreen: "On Demand", platforms: .both),
        SettingsItemV2(id: "localOnly", area: .profile, subScreen: "On Demand", platforms: .both),
        SettingsItemV2(id: "continueWatchingRail", area: .profile, subScreen: "On Demand", platforms: .both),
        SettingsItemV2(id: "newlyAddedRail", area: .profile, subScreen: "On Demand", platforms: .both),
        // The TMDB rails (Featured / Trending / For you /
        // Highest rated / curated lists) and the imported
        // rail are iPhone surfaces; M11c cut them on TV
        // deliberately, so TV shows no switch for a rail
        // it does not draw.
        SettingsItemV2(id: "tmdbRailToggles", area: .profile, subScreen: "On Demand", platforms: .iOSOnly),
        SettingsItemV2(id: "importedVideosRail", area: .profile, subScreen: "On Demand", platforms: .iOSOnly),
        SettingsItemV2(id: "genreRails", area: .profile, subScreen: "Genre rails", platforms: .both),
        SettingsItemV2(id: "decadeRails", area: .profile, subScreen: "Decade rails", platforms: .both),
        SettingsItemV2(id: "curatedTmdbLists", area: .profile, subScreen: "TMDB lists", platforms: .iOSOnly),
        SettingsItemV2(id: "filmDetailsToggles", area: .profile, subScreen: "Film details", platforms: .both),
        SettingsItemV2(id: "watchProviders", area: .profile, subScreen: "Watch providers", platforms: .both),
        SettingsItemV2(id: "recentlyWatched", area: .profile, subScreen: "Recently Watched", platforms: .both),

        // Old: "VPN" (the full detection readout). The
        // proxy log is NEW to v2 Settings — the player
        // error copy has pointed at "Settings → Tools"
        // since v1, but the v2 Settings never grew the
        // section; Playback is its home now and the copy
        // says so. There are no engine preferences to
        // move: routing is automatic, and the screen says
        // that instead of inventing a switch.
        SettingsItemV2(id: "engineRouting", area: .playback, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "vpnStatus", area: .playback, subScreen: "VPN", platforms: .both),
        SettingsItemV2(id: "proxyLog", area: .playback, subScreen: "Proxy log", platforms: .both),

        // Old: the import/export rows buried in "On Demand
        // sources", "Sync", "TMDB API key", "TMDB cache".
        // Storage is new (one file-size read, held in
        // state). No reset exists in the app and none is
        // invented here: deleting sources and clearing
        // the TMDB cache are the destructive tools there
        // are, each at the bottom of its own screen.
        SettingsItemV2(id: "configImportURL", area: .data, subScreen: "Import config", platforms: .both),
        SettingsItemV2(id: "configImportFile", area: .data, subScreen: "Import config", platforms: .iOSOnly),
        SettingsItemV2(id: "configExport", area: .data, subScreen: nil, platforms: .iOSOnly),
        SettingsItemV2(id: "iCloudSync", area: .data, subScreen: "iCloud sync", platforms: .both),
        SettingsItemV2(id: "tmdbKey", area: .data, subScreen: "TMDB", platforms: .both),
        SettingsItemV2(id: "tmdbCache", area: .data, subScreen: "TMDB", platforms: .both),
        SettingsItemV2(id: "storage", area: .data, subScreen: nil, platforms: .both),

        // Old: "About" (one paragraph; the version lived
        // only on the profile gate / the TV tab).
        SettingsItemV2(id: "versionAndMilestone", area: .about, subScreen: nil, platforms: .both),
        SettingsItemV2(id: "deviceStoreNote", area: .about, subScreen: nil, platforms: .both),
    ]

    nonisolated static func items(in area: SettingsAreaV2) -> [SettingsItemV2] {
        inventory.filter { $0.area == area }
    }
}

// MARK: - At-a-glance status

/// The one-line status each Settings root row (and each
/// source row) shows without drilling in. Pure over
/// counts the caller already holds — user-scale rows and
/// service counts, never catalog work on a view path
/// (Settings was v1's 29.8s hang site; B.4).
enum SettingsStatusLogicV2 {

    /// "5 sources · 4 on", plus "· 1 needs attention"
    /// when a switched-on source failed its last load,
    /// or "· 2 not loaded yet" when some never loaded.
    /// Attention outranks not-loaded: a failure is the
    /// thing to fix first, and the Sources screen shows
    /// both per row anyway.
    nonisolated static func sourcesSubtitle(
        total: Int, on: Int, failed: Int, notLoaded: Int
    ) -> String {
        guard total > 0 else { return "No sources yet" }
        var parts = ["\(total) source\(total == 1 ? "" : "s")", "\(on) on"]
        if failed > 0 {
            parts.append("\(failed) need\(failed == 1 ? "s" : "") attention")
        } else if notLoaded > 0 {
            parts.append("\(notLoaded) not loaded yet")
        }
        return parts.joined(separator: " · ")
    }

    /// The Profile row: who's watching, and how many
    /// profiles there are to switch between.
    nonisolated static func profileSubtitle(
        activeName: String?, profileCount: Int
    ) -> String {
        guard let activeName, !activeName.isEmpty else { return "No profile yet" }
        return profileCount > 1
            ? "\(activeName) · \(profileCount) profiles"
            : activeName
    }

    /// The Data row: sync and the TMDB key's PRESENCE —
    /// never any part of the key itself.
    nonisolated static func dataSubtitle(
        iCloudAvailable: Bool, tmdbKeySaved: Bool
    ) -> String {
        let sync = iCloudAvailable ? "iCloud sync on" : "iCloud sync off"
        let key = tmdbKeySaved ? "TMDB key saved" : "No TMDB key"
        return "\(sync) · \(key)"
    }

    /// The Playback row: whether the proxy has anything
    /// to show yet this session.
    nonisolated static func playbackSubtitle(proxyEntries: Int) -> String {
        proxyEntries == 0
            ? "Automatic player · proxy log empty"
            : "Automatic player · \(proxyEntries) proxy request\(proxyEntries == 1 ? "" : "s")"
    }

    /// One source row's counts fragment: channels and/or
    /// titles, only the halves that apply and only once
    /// counted — a nil count is "not counted yet", never
    /// a made-up zero, and a VOD-only source never shows
    /// "0 channels".
    nonisolated static func countsText(
        isLive: Bool, isVod: Bool,
        channels: Int?, titles: Int?
    ) -> String? {
        var parts: [String] = []
        if isLive, let channels {
            parts.append("\(channels) channel\(channels == 1 ? "" : "s")")
        }
        if isVod, let titles {
            parts.append(SettingsViewLogicV2.titlesText(titles))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A source's load state in one fragment, from its
    /// stamps alone: the failure plainly, "Not loaded
    /// yet", or nil when it loaded cleanly (the caller
    /// renders the relative date, which needs a view's
    /// clock). A failure AFTER a successful load still
    /// reads as a failure — the stamps say the last
    /// attempt failed, and hiding that behind an old
    /// success date is how a dead source looks healthy.
    nonisolated static func loadStateText(
        lastFetchedAt: Date?, lastFetchError: String?
    ) -> String? {
        if let lastFetchError, !lastFetchError.isEmpty {
            return lastFetchedAt == nil
                ? "Could not load: \(lastFetchError)"
                : "Last load failed: \(lastFetchError)"
        }
        return lastFetchedAt == nil ? "Not loaded yet" : nil
    }

    /// A source address as a screen may show it. The
    /// user typed it and it is their device, but a
    /// playlist address can carry its sign-in in the
    /// query (an Xtream get.php with username and
    /// password), and a Settings screen is exactly what
    /// gets screenshotted into a bug report. Sensitive
    /// query values and any userinfo password are
    /// replaced; host, path and harmless parameters stay,
    /// so the row still identifies the source. The stored
    /// address is never changed — this is display only.
    nonisolated static func displayURL(_ raw: String) -> String {
        guard var components = URLComponents(string: raw),
              components.scheme != nil else { return raw }
        if components.password != nil { components.password = String(repeating: "•", count: 4) }
        if let items = components.queryItems {
            components.queryItems = items.map { item in
                let name = item.name.lowercased()
                let sensitive = ["pass", "token", "secret", "key", "auth", "credential"]
                    .contains { name.contains($0) }
                return sensitive
                    ? URLQueryItem(name: item.name, value: "••••")
                    : item
            }
        }
        // Path sign-ins too (Dec 10): query masking alone
        // left /live/<user>/<pass>/ readable.
        return DiagnosticsRedaction.redact(components.string ?? raw)
    }

    /// Bytes as a storage line. ByteCountFormatter is
    /// the platform's own wording; zero / unknown says
    /// so rather than "Zero KB".
    nonisolated static func storageText(bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "Not measured yet" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

/// The store's size on disk: the SQLite file plus its
/// write-ahead log and shared-memory siblings, one
/// attributes read each. Called at a load boundary and
/// held in state — never in a body getter.
enum SettingsStorageV2 {
    nonisolated static func storeBytes(at url: URL) -> Int64? {
        var total: Int64 = 0
        var found = false
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            if let size = (try? FileManager.default
                .attributesOfItem(atPath: path))?[.size] as? NSNumber {
                total += size.int64Value
                found = true
            }
        }
        return found ? total : nil
    }
}
