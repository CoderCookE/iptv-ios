// GuideCategorySpeedTests.swift
//
// Dec 11, 2026, Eric: the TV Guide "very slow to change
// categories". The pick was in the only scan cache key,
// so every pick re-walked the catalog and re-classified
// adult categories (ICU fold per row). These pin bounded
// work by count, never wall clock: a pick after the base
// examines its bucket, counts do not move between picks,
// favorites and kids approved-only are unchanged, and a
// true filter change re-walks.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct GuideCategorySpeedTests {

    private func makeService() throws -> GuideCatalogService {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func add(_ key: String, _ name: String, _ cats: [String],
                 country: String = "us", guide: Bool = true) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "p1", name: name,
                country: country,
                primaryStreamURL: "https://x/\(key).m3u8",
                hasGuideData: guide, isPlayable: true,
                categoryKeys: IngestProjection.paddedKeys(cats),
                nameSearch: name.lowercased(), tvgKey: key))
        }
        for index in 0..<400 {
            add("news\(index)", "News \(index)", ["News"])
        }
        add("s1", "Alpha Sport", ["Sports"])
        add("s2", "Beta Sport", ["Sports", "News"])
        add("s3", "Gamma Sport", ["Sports"], guide: false)
        add("x1", "Adult One", ["XXX | Adult"])
        try context.save()
        return GuideCatalogService(container: container)
    }

    @Test func pickTouchesOnlyItsBucket() async throws {
        let service = try makeService()
        var filter = GuideFilterV2(
            slugs: ["p1"], favoriteKeys: ["s2"], adultVisible: false)
        filter.kidsRestriction = KidsRestrictionV2()
        let all = await service.scan(filter)
        #expect(all.baseRebuilt)
        #expect(all.rowsExamined == 404)
        #expect(all.categoryCounts["Sports"] == 3)
        #expect(all.favoritesCount == 1)
        #expect(!all.keys.contains("x1"))

        filter.category = "Sports"
        let sports = await service.scan(filter)
        #expect(!sports.baseRebuilt)
        #expect(!sports.heldRowsRebuilt)
        #expect(sports.rowsExamined == 3)
        #expect(sports.keys == ["s1", "s2", "s3"])
        // Counts are the base's, identical across picks.
        #expect(sports.categoryCounts == all.categoryCounts)
        #expect(sports.total == all.total)
        #expect(sports.countryCounts == ["us": 3])
        #expect(!sports.ranOnMainThread)

        filter.category = nil
        filter.favoritesOnly = true
        let favorites = await service.scan(filter)
        #expect(!favorites.baseRebuilt)
        #expect(favorites.rowsExamined == 1)
        #expect(favorites.keys == ["s2"])

        // A true filter input re-walks, and Only guide
        // data's blocked count still predicts the pick.
        filter.favoritesOnly = false
        filter.category = "Sports"
        filter.onlyGuideData = true
        let guided = await service.scan(filter)
        #expect(guided.baseRebuilt)
        #expect(guided.keys == ["s1", "s2"])
        #expect(guided.guideDataBlockedCount == 1)
    }

    @Test func kidsApprovedOnlyThroughBuckets() async throws {
        let service = try makeService()
        var filter = GuideFilterV2(slugs: ["p1"], adultVisible: true)
        filter.kidsRestriction = KidsRestrictionV2(
            isKids: true, approvedChannelKeys: ["s1", "news3"])
        let all = await service.scan(filter)
        #expect(all.total == 2)
        filter.category = "Sports"
        let sports = await service.scan(filter)
        #expect(!sports.baseRebuilt)
        #expect(sports.keys == ["s1"])
        #expect(sports.categoryCounts["News"] == 1)
    }

    @Test func timingLineNamesTheWork() {
        var result = GuideScanResultV2()
        result.keys = ["a", "b"]
        result.scanMilliseconds = 4
        result.rowsExamined = 2
        let line = GuideScanTimingV2.line(
            selection: "Sports", result: result, pageMilliseconds: 30)
        #expect(line.contains("Sports: scan 4 ms + page 30 ms"))
        #expect(line.contains("bucket only"))
    }
}
