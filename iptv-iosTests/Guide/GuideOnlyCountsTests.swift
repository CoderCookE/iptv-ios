// GuideOnlyCountsTests.swift
//
// Dec 10, 2026: Guide Only counts must predict the grid,
// and the empty state names which EPG situation it is.
// Written, not run - no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct GuideOnlyCountsTests {

    @Test func countsEqualRowsUnderGuideOnly() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(_ key: String, _ cat: String, guide: Bool, playable: Bool = true) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "river", name: key,
                primaryStreamURL: "http://x.example/\(key).ts",
                hasGuideData: guide, isPlayable: playable,
                categoryKeys: ";\(cat);", nameSearch: key))
        }
        channel("n1", "News", guide: true)
        channel("n2", "News", guide: false)
        channel("s1", "Sports", guide: false)
        channel("s2", "Sports", guide: true, playable: false)
        try context.save()
        let service = GuideCatalogService(container: container)
        var filter = GuideFilterV2(slugs: ["river"], onlyGuideData: true)
        let scan = await service.scan(filter)
        #expect(scan.keys == ["n1"])
        // No Sports count leading to an empty grid: its
        // matched channel is unplayable, its playable one
        // unmatched, and counts apply every clause.
        #expect(scan.categoryCounts == ["News": 1])
        #expect(scan.guideDataCount == 2)
        // Tapping News shows exactly its count.
        filter.category = "News"
        let tapped = await service.scan(filter, refreshEpoch: 1)
        #expect(tapped.keys.count == scan.categoryCounts["News"])
    }

    @Test func emptySentencesAreDifferentSituations() {
        func sentence(
            loading: Bool = false, absent: Bool = false,
            never: Bool = false, error: String? = nil,
            matched: Int = 0
        ) -> String? {
            GuideOnlyEmptyV2.sentence(
                onlyGuideData: true, blockedCount: 400,
                guideDataCount: matched, total: 26624,
                epgLoading: loading, epgAbsent: absent,
                epgNeverLoaded: never, epgError: error)
        }
        #expect(sentence(loading: true)?.contains("still loading") == true)
        #expect(sentence(absent: true)?.contains("no enabled playlist") == true)
        #expect(sentence(error: "HTTP 500")?.contains("failed") == true)
        #expect(sentence(never: true)?.contains("hasn't been loaded") == true)
        #expect(sentence(matched: 12)?.contains("12 of 26624") == true)
        // Not the cause, no sentence.
        #expect(GuideOnlyEmptyV2.sentence(
            onlyGuideData: false, blockedCount: 400,
            guideDataCount: 0, total: 1, epgLoading: false,
            epgAbsent: false, epgNeverLoaded: false,
            epgError: nil) == nil)
    }

    @Test func rowLoadingVersusUnknown() {
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: true, isEpgLoading: true) == .loading)
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: true, isEpgLoading: false) == .unknown)
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: false, isEpgLoading: true) == .blocks)
    }
}
