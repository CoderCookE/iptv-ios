// SettingsViewLogicV2.swift
//
// The v2 Settings surface's pure logic — Milestone 6 of
// the rebuild (docs/REBUILD.md B.7, B.4): everything the
// Settings view renders that can be decided from values
// alone lives here, out of the view, so the tests pin it
// and the view's body stays a rendering of held state —
// never a computation over the catalog (A.3's lesson:
// Settings' 29.8s freeze was body-path catalog work).
//
// The wording is v1 SettingsView's, clause for clause:
// subtitles, the counts-signature refresh boundary, the
// combined on/off state, the unloaded-source selection,
// and the Load-missing-titles message. What feeds them
// changed — counts arrive from FilmCatalogService
// (B.7: "counts from FilmCatalogService"), load state
// from the shared GuideLoadCenter snapshots — what they
// SAY did not.

import Foundation

enum SettingsViewLogicV2 {

    // MARK: - Counts signature

    /// The counts pass's refresh boundary: the source set
    /// plus each source's last-load stamp. A load anywhere
    /// in the app stamps lastFetchedAt when it completes,
    /// so returning to Settings after loading titles
    /// elsewhere re-runs the pass exactly once; ordinary
    /// body passes never do. (v1's countsSignature.)
    static func countsSignature(
        playlists: [(slug: String, lastFetchedAt: Date?)],
        sources: [(id: String, lastFetchedAt: Date?)]
    ) -> String {
        let playlistPart = playlists.map {
            "\($0.slug)@\($0.lastFetchedAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: ",")
        let archivePart = sources.map {
            "\($0.id)@\($0.lastFetchedAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: ",")
        return playlistPart + "|" + archivePart
    }

    // MARK: - Loaded, but empty?

    /// Whether a playlist's stamp disagrees with the
    /// catalog: stamped loaded, yet the kinds it feeds
    /// hold nothing for it. Counts are the caller's
    /// committed reality (indexed channel count, distinct
    /// title count); nil means not counted yet and never
    /// condemns a source. A both-kind panel with only
    /// channels (or only titles) is real and stays loaded.
    static func isLoadedButEmpty(
        kind: PlaylistKind, lastFetchedAt: Date?,
        channelCount: Int?, titleCount: Int?
    ) -> Bool {
        guard lastFetchedAt != nil else { return false }
        let channels = kind.isLive ? channelCount : 0
        let titles = kind.isVod ? titleCount : 0
        guard let channels, let titles else { return false }
        return channels + titles == 0
    }

    // MARK: - Combined on/off state

    /// Every On Demand source switched on, M3U playlists
    /// and Archive / API sources together — for the
    /// combined count line. The inputs are the EFFECTIVE
    /// states (profile-aware), computed by the caller
    /// through ProfileStoreV2.
    static func enabledCount(vodPlaylistStates: [Bool], archiveStates: [Bool]) -> Int {
        vodPlaylistStates.filter { $0 }.count + archiveStates.filter { $0 }.count
    }

    /// Whether every On Demand source is switched on.
    /// False when there are no sources at all, so the All
    /// on/off button never offers "All off" on an empty
    /// list.
    static func allSourcesOn(vodPlaylistStates: [Bool], archiveStates: [Bool]) -> Bool {
        let total = vodPlaylistStates.count + archiveStates.count
        return total > 0
            && vodPlaylistStates.allSatisfy { $0 }
            && archiveStates.allSatisfy { $0 }
    }

    // MARK: - Unloaded selection

    /// The ids of sources switched on that have no stored
    /// titles yet — the ones "Load missing titles" loads.
    /// A nil counts pass means "unknown", NOT zero: the
    /// selection is empty until the first pass lands, so
    /// the section never flashes the wrong rows. (v1's
    /// unloadedEnabledSources guard, kept.)
    static func unloadedEnabledIds(
        entries: [(id: String, isEnabled: Bool)],
        counts: [String: Int]?
    ) -> [String] {
        guard let counts else { return [] }
        return entries
            .filter { $0.isEnabled && (counts[$0.id] ?? 0) == 0 }
            .map(\.id)
    }

    /// The KnownOnDemandSources entries never imported as
    /// rows — each gets an Add button in Settings.
    static func missingKnownEntries(existingIds: Set<String>) -> [KnownOnDemandSources.Entry] {
        KnownOnDemandSources.all.filter { !existingIds.contains($0.id) }
    }

    /// The v2 row a known entry becomes when the user taps
    /// Add: switched on, never loaded yet. (v1's
    /// Entry.makeSource, onto OnDemandSourceV2; seed
    /// queries land in the justified blob via
    /// setSeedQueries.)
    static func makeSourceV2(from entry: KnownOnDemandSources.Entry) -> OnDemandSourceV2 {
        let source = OnDemandSourceV2(
            id: entry.id,
            type: entry.type,
            name: entry.name,
            isEnabled: true,
            mediaType: entry.mediaType,
            licenseFilter: entry.licenseFilter,
            licenseFilterQuery: entry.licenseFilterQuery,
            notes: "",
            collection: entry.collection,
            kind: entry.kind,
            apiBaseUrl: entry.apiBaseUrl
        )
        source.setSeedQueries(entry.seedQueries)
        // The profile tapping Add is the one it turns on
        // for (SourceEnablementV2).
        source.addedByProfileId = SourceEnablementV2.currentProfileId()
        return source
    }

    // MARK: - Subtitles

    /// "3 titles" / "1 title" — the shared fragment.
    static func titlesText(_ count: Int) -> String {
        "\(count) title\(count == 1 ? "" : "s")"
    }

    /// Second line under an On Demand playlist's name: its
    /// title count, or why it has none yet. A load failure
    /// is shown plainly instead of a bare zero; a nil count
    /// renders as "Counting titles…", never a wrong zero.
    /// `loadingLabel` is the shared load-centre label while
    /// a load is in flight; `stateSuffix` is
    /// playlistStateSuffix's output.
    static func vodSubtitle(
        count: Int?,
        lastFetchedAt: Date?,
        lastFetchError: String?,
        loadingLabel: String?,
        stateSuffix: String
    ) -> String {
        let titles = count.map(titlesText)
        var base: String
        if lastFetchedAt == nil {
            base = "Not loaded yet — tap “Load missing titles” below or open the On Demand tab"
        } else if let error = lastFetchError {
            base = titles.map { "\($0) · last load failed: \(error)" }
                ?? "Last load failed: \(error)"
        } else {
            base = titles ?? "Counting titles…"
        }
        if let loadingLabel {
            base += " · \(loadingLabel)"
        }
        return base + stateSuffix
    }

    /// Second line under an Archive / API source's name:
    /// its kind and title count, or why it has none yet.
    static func archiveSubtitle(
        kindLabel: String,
        count: Int?,
        lastFetchedAt: Date?,
        lastFetchError: String?
    ) -> String {
        let titles = count.map(titlesText)
        if lastFetchedAt == nil {
            return "\(kindLabel) · Not loaded yet — tap “Load missing titles” below or open the On Demand tab"
        }
        if let error = lastFetchError {
            let titlesPart = titles.map { "\($0) · " } ?? ""
            return "\(kindLabel) · \(titlesPart)last load failed: \(error)"
        }
        return "\(kindLabel) · \(titles ?? "Counting titles…")"
    }

    /// " · Sign-in saved: … · VPN only · locked · Off" (or
    /// "" when there is nothing to add): the auth /
    /// VPN-only / off state a playlist row shows. The VPN
    /// fragment is the caller's rendering of the shared
    /// VpnMonitor state, passed in as a value.
    static func playlistStateSuffix(
        authKindLabel: String?,
        vpnFragment: String?,
        isEnabled: Bool
    ) -> String {
        var parts: [String] = []
        if let authKindLabel {
            parts.append("Sign-in saved: \(authKindLabel)")
        }
        if let vpnFragment {
            parts.append(vpnFragment)
        }
        if !isEnabled { parts.append("Off") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    /// The VPN fragment of a row suffix / subtitle, from
    /// the monitor's three-state verdict: "VPN only ·
    /// VPN connected", "VPN only · locked (Private Relay
    /// only)", or "VPN only · locked". Nil when the
    /// playlist is not VPN-only.
    static func vpnFragment(vpnOnly: Bool, vpnDetected: Bool, privateRelayOnly: Bool) -> String? {
        guard vpnOnly else { return nil }
        if vpnDetected { return "VPN only · VPN connected" }
        if privateRelayOnly { return "VPN only · locked (Private Relay only)" }
        return "VPN only · locked"
    }

    /// One line for a Live TV playlist row: kind, sign-in
    /// state, the load-centre stage label, VPN state, and
    /// whether it is switched on. (v1's sourceSubtitle.)
    static func liveSubtitle(
        kindLabel: String,
        authKindLabel: String?,
        loadLabel: String,
        vpnFragment: String?,
        isEnabled: Bool
    ) -> String {
        var parts: [String] = [kindLabel]
        parts.append(authKindLabel.map { "Sign-in saved: \($0)" } ?? "No sign-in")
        parts.append(loadLabel)
        if let vpnFragment {
            parts.append(vpnFragment)
        }
        if !isEnabled { parts.append("Off") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Load missing titles

    /// The Load-missing-titles result line: what loaded,
    /// and what failed with its reason — a source that
    /// still shows 0 titles afterwards says why in its own
    /// subtitle, and this line says it here too.
    static func loadMissingMessage(loaded: Int, failed: [String]) -> String {
        if failed.isEmpty {
            return loaded > 0
                ? "Loaded \(loaded) title\(loaded == 1 ? "" : "s")."
                : "Nothing to load — every switched-on source already has titles."
        }
        return "Loaded \(loaded) title\(loaded == 1 ? "" : "s"). Failed: \(failed.joined(separator: "; "))"
    }

    // MARK: - Watch providers (M9)

    /// One provider's Settings row, as values: the
    /// directory's (or the pref row's) name, the
    /// category it was last seen in, and its on/off
    /// state. A provider with no preference row defaults
    /// to ON — the store's rule (a no-row provider is
    /// enabled; turning one off is what creates a row).
    struct ProviderToggleRowV2: Equatable, Identifiable {
        var providerId: Int
        var name: String
        var category: WatchProviderCategoryV2
        var isEnabled: Bool
        var id: Int { providerId }
    }

    /// One category's Settings section: its rows sorted
    /// by name, and whether every row is on (the header
    /// button offers "All off" then, "All on"
    /// otherwise — v1's rule).
    struct ProviderToggleGroupV2: Equatable, Identifiable {
        var category: WatchProviderCategoryV2
        var rows: [ProviderToggleRowV2]
        var id: String { category.rawValue }
        var allOn: Bool { !rows.isEmpty && rows.allSatisfy(\.isEnabled) }
    }

    /// The Watch providers sections' content: the TMDB
    /// directory UNION the recorded preferences, grouped
    /// by the category each provider was last seen in
    /// (Other when never seen), in the canonical order.
    /// A provider seen in a title but missing from the
    /// directory still lists — its name comes from its
    /// preference row. Pure values in, values out: the
    /// view renders the result and writes toggles back
    /// through the cache store.
    static func watchProviderGroups(
        directory: [TmdbProviderV2],
        prefs: [Int: ProviderPrefStateV2]
    ) -> [ProviderToggleGroupV2] {
        var rowsById: [Int: ProviderToggleRowV2] = [:]
        for provider in directory {
            let pref = prefs[provider.providerId]
            rowsById[provider.providerId] = ProviderToggleRowV2(
                providerId: provider.providerId,
                name: provider.providerName,
                category: WatchProviderCategoryV2.canonical(
                    pref?.lastSeenCategory ?? ""),
                isEnabled: pref?.isEnabled ?? true)
        }
        for (providerId, pref) in prefs where rowsById[providerId] == nil {
            rowsById[providerId] = ProviderToggleRowV2(
                providerId: providerId,
                name: pref.name,
                category: WatchProviderCategoryV2.canonical(pref.lastSeenCategory),
                isEnabled: pref.isEnabled)
        }
        let grouped = Dictionary(
            grouping: Array(rowsById.values), by: { $0.category })
        return WatchProviderCategoryV2.ordered.compactMap { category in
            guard let rows = grouped[category] else { return nil }
            return ProviderToggleGroupV2(
                category: category,
                rows: rows.sorted { $0.name < $1.name })
        }
    }

    // MARK: - Imported videos (M9e)

    /// One Settings group of imported videos: a
    /// playlist's videos under its title (with the
    /// playlistKey, so the whole playlist can be
    /// removed at once), or the single videos under
    /// "Single videos" (playlistKey nil).
    struct ImportedVideoGroupV2: Equatable, Identifiable {
        var group: String
        var playlistKey: String?
        var videos: [ImportedVideoValueV2]
        var id: String { group }
    }

    /// Group imported videos for the Settings manager:
    /// by group title, groups name-sorted, videos in
    /// import order inside a group (v1's grouping).
    static func importedVideoGroups(
        _ videos: [ImportedVideoValueV2]
    ) -> [ImportedVideoGroupV2] {
        let grouped = Dictionary(grouping: videos, by: \.groupTitle)
        return grouped
            .map { (title, members) in
                ImportedVideoGroupV2(
                    group: title,
                    playlistKey: members.first?.playlistKey.isEmpty == true
                        ? nil : members.first?.playlistKey,
                    videos: members.sorted { $0.importedAt < $1.importedAt })
            }
            .sorted { $0.group < $1.group }
    }
}

// MARK: - The known On Demand sources (moved from v1's
// OnDemandSourceLoader.swift at M10)

/// The web app's frozen config v2 Archive / API On Demand sources
/// (the `onDemandSources` of config/playlists.json in
/// CoderCookE/iptv, version 2) — the 9 Internet Archive collections
/// plus the NASA API source. Copied here verbatim: ids, names,
/// collections, kinds, media types, licence filters and the NASA
/// search base + seed queries.
///
/// Why this list lives in the app at all: the app ships with no
/// playlists, and these 10 sources only ever existed as rows once
/// a version-2 config file was imported. Eric imported a file
/// without them (an older copy with no `onDemandSources` array),
/// so Settings showed only the 3 M3U sources and nothing anywhere
/// said the other 10 were missing — the import just said
/// "Imported N playlists". This catalogue lets Settings list the
/// sources that were never imported, with an Add button that
/// creates the row from the definition below — no config file
/// needed for these ten. No M3U playlist URL is bundled here:
/// the 3 M3U sources still come only from a config import or Add
/// Playlist, and nothing here is a credential. If the web app's
/// frozen config ever changes, update this list with it.
enum KnownOnDemandSources {

    struct Entry: Identifiable {
        var id: String
        var type: OnDemandSourceType
        var name: String
        var mediaType: String
        var licenseFilter: String
        var licenseFilterQuery: String?
        var collection: String?
        var kind: String?
        var apiBaseUrl: String?
        var seedQueries: [String]

        /// Short kind label for the Settings row subtitle — the
        /// same mapping as OnDemandSourceV2.kindLabel.
        var kindLabel: String {
            switch type {
            case .m3u: return "Playlist"
            case .archive_collection: return "Internet Archive"
            case .archive_api: return "NASA API"
            }
        }

        // M10: v1's Entry.makeSource() (which built a v1
        // OnDemandSource row) does not move with the
        // table — SettingsViewLogicV2.makeSourceV2(from:)
        // above is its v2 form, building OnDemandSourceV2.
    }

    static let all: [Entry] = [
        Entry(id: "ia-feature", type: .archive_collection,
              name: "Internet Archive · Feature Films",
              mediaType: "movies", licenseFilter: "none",
              licenseFilterQuery: nil,
              collection: "feature_films", kind: "feature",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-tv", type: .archive_collection,
              name: "Internet Archive · TV",
              mediaType: "movies", licenseFilter: "none",
              licenseFilterQuery: nil,
              collection: "television", kind: "tv",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-cartoons", type: .archive_collection,
              name: "Internet Archive · Cartoons & Animation",
              mediaType: "movies", licenseFilter: "none",
              licenseFilterQuery: nil,
              collection: "animationandcartoons", kind: "cartoons",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-docs", type: .archive_collection,
              name: "Internet Archive · Prelinger / Documentaries",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "prelinger", kind: "docs",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-classictv", type: .archive_collection,
              name: "Internet Archive · Classic TV",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "classic_tv", kind: "classictv",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-vhsvault", type: .archive_collection,
              name: "Internet Archive · VHS Vault",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "vhsvault", kind: "vhsvault",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-fedflix", type: .archive_collection,
              name: "Internet Archive · FedFlix / US Government Films",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "FedFlix", kind: "fedflix",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-avgeeks", type: .archive_collection,
              name: "Internet Archive · A/V Geeks Ephemeral Films",
              mediaType: "movies",
              licenseFilter: "publicdomain-or-unlicensed",
              licenseFilterQuery: "(licenseurl:*publicdomain* OR -licenseurl:[* TO *])",
              collection: "avgeeks", kind: "avgeeks",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-newsreels", type: .archive_collection,
              name: "Internet Archive · Universal Newsreels",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "universal_newsreels", kind: "newsreels",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "nasa", type: .archive_api,
              name: "NASA Image & Video Library",
              mediaType: "video", licenseFilter: "publicdomain",
              licenseFilterQuery: nil,
              collection: nil, kind: nil,
              apiBaseUrl: "https://images-api.nasa.gov/search",
              seedQueries: ["Apollo 11", "Mars rover",
                            "International Space Station",
                            "Earth from space", "Hubble",
                            "rocket launch"]),
    ]

    static func entry(for id: String) -> Entry? {
        all.first { $0.id == id }
    }
}
