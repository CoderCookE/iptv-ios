// WatchProviderLinksV2Tests.swift
//
// Milestone 9 of the rebuild (docs/REBUILD.md B.7):
// the Where-to-watch link rules, pinned as pure
// values —
//
//   - a service with a verified search URL links to
//     the service itself (its title search), never to
//     an invented per-title page;
//   - a service without one falls back to the TMDB
//     watch page, flagged as the fallback so the UI
//     labels it ("Open via TMDB") instead of dressing
//     it up as the service;
//   - with neither, there is no link at all;
//   - grouping is by canonical category in the
//     canonical order, priority-sorted inside a group;
//   - the free rule is strict: only TMDB's free/ads
//     categories count as free.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct WatchProviderLinksV2Tests {

    private func provider(
        _ id: Int, _ name: String, priority: Int? = nil
    ) -> TmdbProviderV2 {
        TmdbProviderV2(
            providerId: id, providerName: name,
            logoPath: nil, displayPriority: priority)
    }

    private func entry(
        _ id: Int, _ name: String,
        category: String, priority: Int? = nil
    ) -> WatchProviderEntryV2 {
        WatchProviderEntryV2(
            provider: provider(id, name, priority: priority),
            category: category)
    }

    @Test func knownServicesLinkToTheirOwnSearch() {
        let netflix = WatchProviderLinksV2.serviceURL(
            for: provider(8, "Netflix"), title: "Dune")
        #expect(netflix?.absoluteString == "https://www.netflix.com/search?q=Dune")
        let tubi = WatchProviderLinksV2.serviceURL(
            for: provider(73, "Tubi TV"), title: "Star Wars")
        #expect(tubi?.absoluteString == "https://tubitv.com/search/Star%20Wars")
        let hoopla = WatchProviderLinksV2.serviceURL(
            for: provider(212, "Hoopla"), title: "Dune")
        #expect(hoopla?.absoluteString == "https://www.hoopladigital.com/search?q=Dune")
    }

    @Test func unknownServiceFallsBackToLabelledTmdbLink() {
        let unknown = provider(999, "Foobar TV")
        #expect(WatchProviderLinksV2.serviceURL(for: unknown, title: "Dune") == nil)

        let movieLink = WatchProviderLinksV2.link(
            for: unknown, title: "Dune", tmdbId: 550, mediaKind: "movie")
        #expect(movieLink?.url.absoluteString
            == "https://www.themoviedb.org/movie/550/watch")
        #expect(movieLink?.isTmdbFallback == true)

        let tvLink = WatchProviderLinksV2.link(
            for: unknown, title: "Dune", tmdbId: 550, mediaKind: "tv")
        #expect(tvLink?.url.absoluteString
            == "https://www.themoviedb.org/tv/550/watch")
        #expect(tvLink?.isTmdbFallback == true)

        // A known service never takes the fallback.
        let netflixLink = WatchProviderLinksV2.link(
            for: provider(8, "Netflix"), title: "Dune",
            tmdbId: 550, mediaKind: "movie")
        #expect(netflixLink?.isTmdbFallback == false)
        #expect(netflixLink?.url.host == "www.netflix.com")

        // No service URL and no TMDB id: no link is
        // invented.
        let noLink = WatchProviderLinksV2.link(
            for: unknown, title: "Dune", tmdbId: nil, mediaKind: "movie")
        #expect(noLink == nil)
    }

    @Test func groupingIsCanonicalOrderedAndPrioritySorted() {
        let entries = [
            entry(2, "Rent Store", category: "Rent", priority: 1),
            entry(8, "Netflix", category: "Subscription", priority: 5),
            entry(73, "Tubi TV", category: "Ads", priority: 2),
            entry(212, "Hoopla", category: "Free", priority: 3),
            entry(10, "Other One", category: "Other providers", priority: 1),
            entry(9, "Second Sub", category: "Subscription", priority: 1),
            entry(11, "Legacy Ads", category: "Free with ads", priority: 1),
        ]
        let groups = WatchProviderLinksV2.grouped(entries)
        #expect(groups.map(\.category)
            == [.free, .ads, .subscription, .rent, .other])
        let ads = groups.first { $0.category == .ads }
        // The legacy stored string lands in Ads too.
        #expect(ads?.entries.map(\.provider.providerId) == [11, 73])
        let subscription = groups.first { $0.category == .subscription }
        #expect(subscription?.entries.map(\.provider.providerId) == [9, 8])
        #expect(WatchProviderLinksV2.grouped([]).isEmpty)
    }

    @Test func freeRuleIsStrictlyFreeAndAds() {
        #expect(WatchProviderLinksV2.isFree(.free))
        #expect(WatchProviderLinksV2.isFree(.ads))
        #expect(!WatchProviderLinksV2.isFree(.subscription))
        #expect(!WatchProviderLinksV2.isFree(.rent))
        #expect(!WatchProviderLinksV2.isFree(.buy))
        #expect(!WatchProviderLinksV2.isFree(.other))
        let legacy = entry(11, "Legacy Ads", category: "Free with ads")
        #expect(WatchProviderLinksV2.isFree(legacy))
        let paid = entry(8, "Netflix", category: "Subscription")
        #expect(!WatchProviderLinksV2.isFree(paid))
    }
}
