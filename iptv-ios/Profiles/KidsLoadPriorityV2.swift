// KidsLoadPriorityV2.swift
//
// Load prioritization in a kids session (Eric, Sun
// Dec 13, 2026: "in a kids profile, we should probably
// also prioritize loading data for things that are
// actually enabled?").
//
// The fence (KidsRestrictionV2) already decides what a
// kid SEES; this decides what the session SPENDS on
// first. One rule object, shared by the three places
// that spend in the background, so prioritization can
// never disagree with enforcement:
//
//   - Guide fetches the session starts on its own
//     (stale refresh, owed refetch): in a kids session
//     only sources holding that kid's approved channels
//     are fetched; a parent-only source's guide waits
//     for a session that can show it. Live is
//     approval-only for kids (no ceiling applies), so
//     approved slugs are the whole live priority set.
//   - Enrichment's capped network claims (30 genre
//     fetches, 30 provider primings per run): in a kids
//     session, titles the kid's own restriction admits -
//     read from the active profile's ROW, the same
//     KidsRestrictionV2 value the catalog filters use -
//     claim first, so the cap is not spent on titles the
//     kid cannot see ahead of ones she can.
//
// Deliberately NOT here: the EPG ingest's wanted set.
// Programmes are a shared store and the tier order
// already commits the current profile's channels first
// (EpgWantedLogicV2); narrowing the wanted set to the
// kid would strip the guide a parent finds on switch
// and force a refetch. Fetch SELECTION is what a kids
// session defers, not what a shared fetch stores.
// User-pressed loads (Refresh all, a source's Refresh
// guide) are also untouched: prioritization orders the
// app's own spending, never refuses Eric's.

import Foundation

nonisolated enum KidsLoadPriorityV2 {

    /// The source slugs holding a kid's approved
    /// channels - the live priority set for a kids
    /// session, derived from the same approved keys the
    /// fence enforces.
    nonisolated static func approvedSlugs(
        approvedChannelKeys: Set<String>
    ) -> Set<String> {
        Set(approvedChannelKeys.compactMap {
            FavoritesScopeV2.slug(ofChannelKey: $0)
        })
    }

    /// May a session-started guide fetch spend on this
    /// source? Standard sessions: always. Kids sessions:
    /// only a source holding an approved channel.
    nonisolated static func guideFetchAllowed(
        isKids: Bool, slug: String, approvedSlugs: Set<String>
    ) -> Bool {
        !isKids || approvedSlugs.contains(slug)
    }

    /// Stable admitted-first ordering, capped: admitted
    /// items keep their relative order and lead, the
    /// rest follow in theirs, and the result never
    /// exceeds `cap`. With every item admitted (or none)
    /// this is the input's own prefix - a standard
    /// profile's claim order is byte-for-byte the scan
    /// order it always was.
    nonisolated static func prioritized<T>(
        _ items: [T], cap: Int, admitted: (T) -> Bool
    ) -> [T] {
        guard cap > 0 else { return [] }
        var admittedItems: [T] = []
        var rest: [T] = []
        for item in items {
            if admitted(item) {
                if admittedItems.count < cap { admittedItems.append(item) }
            } else if rest.count < cap {
                rest.append(item)
            }
            if admittedItems.count >= cap && rest.count >= cap { break }
        }
        return Array((admittedItems + rest).prefix(cap))
    }
}
