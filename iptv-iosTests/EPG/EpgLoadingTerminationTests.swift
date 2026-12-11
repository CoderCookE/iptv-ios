// EpgLoadingTerminationTests.swift
//
// Dec 11, 2026 (Eric, Apple TV: "the EPG guide are
// just always 'loading'"). Pinned here: stored
// channels without a completion stamp can fetch a
// guide, a guide fetched against a partial catalog is
// owed again, and an attempt that ends without data
// stops the rows saying Loading - while a retry in
// flight says it again.

import Foundation
import Testing
@testable import iptv_ios

struct EpgLoadingTerminationTests {

    @Test func partialCatalogCanFetchItsGuide() {
        // The A8 case: tens of thousands of channels
        // committed, load cut off, no stamp.
        #expect(EpgFetchEligibilityV2.hasChannelsToGuide(
            channelsLoadedAt: nil, storedChannels: 23_596))
        #expect(!EpgFetchEligibilityV2.hasChannelsToGuide(
            channelsLoadedAt: nil, storedChannels: 0))
        #expect(EpgFetchEligibilityV2.hasChannelsToGuide(
            channelsLoadedAt: Date(), storedChannels: 0))
    }

    @Test func guideAgainstPartialCatalogIsOwedAgain() {
        let guide = Date(timeIntervalSince1970: 1_000)
        let channels = Date(timeIntervalSince1970: 2_000)
        #expect(EpgFetchEligibilityV2.guidePredatesChannels(
            guideLoadedAt: guide, channelsLoadedAt: channels))
        #expect(!EpgFetchEligibilityV2.guidePredatesChannels(
            guideLoadedAt: channels, channelsLoadedAt: guide))
        #expect(!EpgFetchEligibilityV2.guidePredatesChannels(
            guideLoadedAt: nil, channelsLoadedAt: channels))
        #expect(!EpgFetchEligibilityV2.guidePredatesChannels(
            guideLoadedAt: guide, channelsLoadedAt: nil))
    }

    @Test func loadingAlwaysEnds() {
        let states = [GuideEpgStateV2(
            slug: "river", hasGuide: true, loaded: false, failed: false)]
        // Owed, nothing attempted yet: Loading, as agreed.
        #expect(GuideEpgLoadingV2.loadingSlugs(
            states: states, downloading: []) == ["river"])
        // The attempt ended without data: not Loading.
        #expect(GuideEpgLoadingV2.loadingSlugs(
            states: states, downloading: [],
            endedWithoutData: ["river"]).isEmpty)
        // A retry in flight is loading again.
        #expect(GuideEpgLoadingV2.loadingSlugs(
            states: states, downloading: ["river"],
            endedWithoutData: ["river"]) == ["river"])
    }

    @Test func diagnosticsNameTheActualState() {
        func line(
            lastFetch: String? = nil, error: String? = nil,
            ended: Bool = false, stamp: Date? = nil, stored: Int = 0
        ) -> String {
            EpgFetchEligibilityV2.diagnosticsLine(
                hasGuide: true, downloading: false,
                lastFetchText: lastFetch, error: error,
                refetchOwed: false, endedWithoutData: ended,
                channelsLoadedAt: stamp, storedChannels: stored,
                guideChannelCount: 4_000, matchedByVariant: 10,
                matchedByName: 5, skippedChannels: 0)
        }
        #expect(line(stored: 23_596).contains("never finished"))
        #expect(line().contains("no channels are stored"))
        #expect(line(ended: true, stored: 10).contains("ended without data"))
        #expect(line(error: "The guide host answered 403.")
            .contains("403"))
        let loaded = line(lastFetch: "Dec 11, 2026 at 9:00 AM",
                          stamp: Date(), stored: 10)
        #expect(loaded.contains("Guide loaded"))
        #expect(loaded.contains("the guide lists"))
    }
}
