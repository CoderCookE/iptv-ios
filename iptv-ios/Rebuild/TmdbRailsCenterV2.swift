// TmdbRailsCenterV2.swift
//
// TMDB rails, held (Eric, Dec 10, 2026 23:16 EST:
// "swapping around in on-demand, causing a bunch of
// weird pop ins and we lose the data in TMDB rails til
// they reload").
//
// The audit: the rails were one @State in each On
// Demand view. A Movies/TV swap overwrote it with
// .loading and cleared the library-match index, so
// swapping BACK re-read five lists and re-ran the
// indexed library match from nothing; every filter
// signature change set matchesLoaded false first, which
// under Hide unplayable blanks or reshuffles the rails
// until the match lands; and .task(id:) cancellation
// could kill the read in flight and leave the loading
// state standing. RailFreeze in name only.
//
// Rails are small - a few hundred titles and a match
// index - so they are simply KEPT here, keyed by
// profile and the whole film filter (mode, sources,
// hidden categories, kids restriction, toggles: exactly
// what the match honoured). Return is instant, a stale
// entry revalidates BEHIND what is on screen and swaps
// in whole, one read per key is ever in flight and it
// runs unstructured so a view disappearing cannot
// cancel it. The profile window warms this same center,
// so a preloaded rail and a navigated-to rail are the
// same object. Bounded: the last eight keys (two modes
// for a household of profiles, with room), never a
// catalog.
//
// Posters were already cache hits (PosterImageCache,
// thumbnailed and cost-limited); the pop-in was the
// rails themselves leaving and returning, and cards
// keep their fixed sizes either way.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Combine
import Foundation
import SwiftData

@MainActor
final class TmdbRailsCenterV2: ObservableObject {
    static let shared = TmdbRailsCenterV2()

    struct Entry: Equatable {
        var rails: OnDemandTmdbRailsV2
        var matchIndex: [String: [FilmRow]] = [:]
        var matchesLoaded = false
        var fetchedAt: Date = Date()
    }

    /// How long an entry is simply believed. The lists
    /// are 24-hour cache-first in the service; the match
    /// is what can go stale when a load lands, and
    /// fifteen minutes behind the screen is plenty.
    nonisolated static let freshSeconds: Double = 15 * 60
    nonisolated static let maxEntries = 8

    @Published private(set) var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var inFlight: [String: Task<Entry?, Never>] = [:]

    /// Profile plus the whole filter: two profiles never
    /// share a match one of them may not see.
    nonisolated static func key(
        profileId: String?, filter: FilmLoadFilterV2
    ) -> String {
        (profileId ?? "default") + "|" + filter.signature
    }

    static func currentKey(filter: FilmLoadFilterV2) -> String {
        // Key presence in the key (never the key): adding
        // one in Settings must not meet a cached no-key.
        key(profileId: UserDefaults.standard.string(
                forKey: AppSettingsKey.activeProfileId),
            filter: filter)
            + "|tmdbKey:\(KeychainHelper.tmdbAPIKey != nil)"
    }

    func entry(forKey key: String) -> Entry? { entries[key] }

    /// Memory pressure: keep the most recent rails (the
    /// ones likely on screen), shed the rest. They
    /// re-read cache-first; nothing user-owned is here.
    func shedKeepingMostRecent() {
        guard let keep = order.last else { return }
        entries = entries.filter { $0.key == keep }
        order = [keep]
    }

    func store(_ entry: Entry, forKey key: String) {
        if entries[key] == nil {
            order.append(key)
            while order.count > Self.maxEntries {
                entries[order.removeFirst()] = nil
            }
        }
        entries[key] = entry
    }

    /// The rails for a filter: held entry at once when
    /// fresh, held entry plus a background revalidate
    /// when stale (the caller shows what it has; the
    /// center publishes the swap), one shared read when
    /// there is nothing yet.
    func load(
        filter: FilmLoadFilterV2, container: ModelContainer
    ) async -> Entry? {
        let key = Self.currentKey(filter: filter)
        // Playing on small hardware: what is held is what
        // there is. A rail read is TMDB traffic plus a
        // catalog match, and neither outranks the stream;
        // the next visit after playback revalidates.
        if BulkWorkPauseV2.isPlaybackPaused { return entries[key] }
        if let held = entries[key] {
            if Date().timeIntervalSince(held.fetchedAt) >= Self.freshSeconds {
                _ = startRead(key: key, filter: filter, container: container)
            }
            return held
        }
        return await startRead(key: key, filter: filter, container: container).value
    }

    private func startRead(
        key: String, filter: FilmLoadFilterV2, container: ModelContainer
    ) -> Task<Entry?, Never> {
        if let running = inFlight[key] { return running }
        let task = Task { @MainActor [weak self] () -> Entry? in
            defer { self?.inFlight[key] = nil }
            guard KeychainHelper.tmdbAPIKey != nil else {
                let entry = Entry(rails: OnDemandTmdbRailsV2(
                    mode: filter.mode, status: .noKey))
                self?.store(entry, forKey: key)
                return entry
            }
            let lists = await TmdbServiceV2(container: container)
                .railLists(mode: filter.mode)
            let rails = OnDemandTmdbRailsV2.finished(
                mode: filter.mode, trending: lists.trending,
                curated: lists.curated)
            guard rails.hasRails else {
                // A failed revalidate never blanks held
                // rails: yesterday's lists beat a hole.
                if let held = self?.entries[key], held.rails.hasRails {
                    return held
                }
                let entry = Entry(rails: rails)
                self?.store(entry, forKey: key)
                return entry
            }
            let titles = rails.allTitles.flatMap { title in
                [title.displayTitle,
                 TmdbServiceV2.cleanTitle(title.displayTitle),
                 title.displayTitle.lowercased(),
                 TmdbServiceV2.cleanTitle(title.displayTitle).lowercased()]
            }
            let matched = await FilmCatalogService(container: container)
                .libraryRows(titled: titles, filter: filter)
            let entry = Entry(
                rails: rails,
                matchIndex: TmdbLibraryMatchV2.index(rows: matched.rows),
                matchesLoaded: true)
            self?.store(entry, forKey: key)
            return entry
        }
        inFlight[key] = task
        return task
    }
}
