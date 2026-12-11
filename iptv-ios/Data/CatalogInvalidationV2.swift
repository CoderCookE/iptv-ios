// CatalogInvalidationV2.swift
//
// One invalidation signal for every user-scale mutation
// a cached surface can go stale across (Eric, Dec 11,
// 2026 00:52 EST: "I cleared my recently watched form
// the settings and the guide didn't update").
//
// The audit first, because most of this was already
// right on paper: both Guides put recents keys,
// favorite keys, the hidden-categories signature, kids
// approvals, slugs and load stamps in their rebuild
// key, and the scan cache key carries the same fields.
// Two holes made that not enough in the room:
//
//   1. The keys are computed from @Query values, and a
//      mutation made in another tab - or in another
//      ModelContext entirely, as playback recording and
//      sync apply both do - is only as visible as
//      SwiftData's query refresh feels like being for a
//      view that is off screen in a TabView. A key that
//      never changes cannot invalidate anything.
//   2. The iPhone Guide's load debounce keyed on
//      filterSignature, which carries category, country
//      and toggles but NOT recents, favorites, hidden
//      categories or approvals - so a mutation during a
//      load slept two seconds, and every load tick
//      cancelled and restarted that sleep. Mutations
//      could starve for the length of a load.
//
// The mechanism, one of it: mutation seams bump this
// epoch (WatchHistoryV2, the favorites toggle, playback
// recording, sync apply, and every profiles-changed
// note, which already covers hidden categories, kids
// approvals, source on/off and profile edits). The
// Guides observe it, put it in their rebuild key, and -
// the part that makes it true rather than hopeful -
// re-read the user-scale inputs fresh from the store
// when it moves (GuideUserInputsV2: recents, favorites,
// hidden live categories; tens of rows, never the
// catalog). The rescan that follows is the existing
// one over the service's held light rows in its actor,
// no store re-read of channels, no main-thread catalog
// work, and a mutation never debounces behind a load
// again. Selection and focus are not touched by an
// invalidation: rows update in place, and a Recently
// Viewed emptied under you shows its honest empty
// state.
//
// Already correct and left alone: source add/remove/
// load (slugs, stamps, refresh ticks), profile switch
// (active id plus a landing reset), adult/country/
// only-guide-data (observed defaults in every key),
// preload adoption (its signature carries recents,
// favorites and hidden, so a mutated filter cannot
// adopt a stale scan).
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Combine
import Foundation
import SwiftData

final class CatalogInvalidationV2: ObservableObject {
    static let shared = CatalogInvalidationV2()

    /// Moves once per user-scale mutation. In rebuild
    /// keys, never in a scan cache key: the scan's own
    /// inputs already say what changed, this says look
    /// again.
    @Published private(set) var epoch = 0

    private var profilesObserver: NSObjectProtocol?

    private init() {
        // Hidden categories, kids approvals, source
        // on/off, profile edits and switches already
        // post this note for sync; riding it means those
        // seams cannot forget to invalidate.
        profilesObserver = NotificationCenter.default.addObserver(
            forName: .iptvProfilesChanged, object: nil, queue: .main
        ) { [weak self] _ in
            self?.epoch += 1
        }
    }

    /// Call after the save, from any thread (playback
    /// recording and sync apply are not on main).
    func bump() {
        if Thread.isMainThread {
            epoch += 1
        } else {
            DispatchQueue.main.async { [weak self] in self?.epoch += 1 }
        }
    }
}

/// The Guide's user-scale inputs as values, read fresh
/// from the store on an invalidation instead of trusting
/// an off-screen query to have noticed.
struct GuideUserInputsV2: Equatable {
    var recentsKeys: [String] = []
    var recentsStored: Bool = false
    var favoriteKeys: Set<String> = []
    var hiddenLive: [String: Set<String>] = [:]

    /// Whose inputs, defaulting to the active profile -
    /// named for the same shared-UserDefaults race as
    /// WatchHistoryV2's deletes (Dec 11, 2026 CI).
    static func read(
        context: ModelContext,
        profileId: String = HistoryProfileV2.currentId()
    ) -> GuideUserInputsV2 {
        let recents = ((try? context.fetch(
            FetchDescriptor<RecentlyWatchedV2>())) ?? [])
            .filter { $0.profileId == profileId }
        let favorites = ((try? context.fetch(
            FetchDescriptor<FavoriteV2>())) ?? [])
            .filter { $0.profileId == profileId }
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>(
                sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let active = GuideProfileSelection.activeProfile(
            profiles: profiles, activeId: profileId)
        return GuideUserInputsV2(
            recentsKeys: RecentlyViewedV2.orderedKeys(
                recents.map { (key: $0.contentKey, watchedAt: $0.watchedAt) }),
            recentsStored: !recents.isEmpty,
            favoriteKeys: Set(favorites.map(\.contentKey)),
            hiddenLive: HiddenCategoriesV2.names(
                active?.settings.hiddenCategories ?? [:], kind: .live))
    }
}
