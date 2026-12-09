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
