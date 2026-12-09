// RelatedFilmsServiceTests.swift
//
// Milestone 3 of the rebuild (docs/REBUILD.md B.7): the
// related-films service's guarantees, ported from v1's
// RelatedFilmsTests. The pure rule keeps the exact
// semantics the detail used to run inside body (same
// group, or within a decade, same kind, never itself),
// and the service computes it in one paged pass over light
// values, honouring source visibility — now from
// FilmSourceV2 records (including the slugless rule),
// with kind read from the stored field.
//
// The executor law has its own suite (RelatedProbeTests).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct RelatedFilmsRuleV2Tests {

    private func candidate(_ key: String, group: String, year: Int) -> RelatedFilmRowV2 {
        RelatedFilmRowV2(key: key, title: key, year: year, group: group, posterURL: "")
    }

    private var target: RelatedTargetV2 {
        RelatedTargetV2(key: "self", kind: "movies", group: "Action", year: 2000)
    }

    @Test func sameGroupIsRelated() {
        #expect(RelatedFilmsV2.isRelated(candidate("a", group: "Action", year: 1970), kind: "movies", to: target))
    }

    @Test func neighbouringDecadeIsRelated() {
        #expect(RelatedFilmsV2.isRelated(candidate("a", group: "Drama", year: 2009), kind: "movies", to: target))
        #expect(RelatedFilmsV2.isRelated(candidate("a", group: "Drama", year: 1990), kind: "movies", to: target))
    }

    @Test func farDecadeAndDifferentGroupIsNotRelated() {
        #expect(!RelatedFilmsV2.isRelated(candidate("a", group: "Drama", year: 1989), kind: "movies", to: target))
    }

    @Test func decadeRuleNeedsBothYears() {
        let yearless = RelatedTargetV2(key: "self", kind: "movies", group: "Action", year: 0)
        #expect(!RelatedFilmsV2.isRelated(candidate("a", group: "Drama", year: 2000), kind: "movies", to: yearless))
        #expect(!RelatedFilmsV2.isRelated(candidate("a", group: "Drama", year: 0), kind: "movies", to: target))
    }

    @Test func kindMustMatchAndSelfIsExcluded() {
        #expect(!RelatedFilmsV2.isRelated(candidate("a", group: "Action", year: 2000), kind: "tv", to: target))
        #expect(!RelatedFilmsV2.isRelated(candidate("self", group: "Action", year: 2000), kind: "movies", to: target))
    }
}

@Suite(.serialized)
struct RelatedFilmsServiceTests {

    /// Insert one film plus (optionally) one source record
    /// for it. slug nil = no source rows at all.
    private func film(
        _ context: ModelContext, _ key: String, _ title: String,
        group: String, year: Int = 2000, kind: String = "movies",
        slug: String?
    ) {
        context.insert(FilmV2(
            key: key, title: title, year: year, group: group, kind: kind,
            nameSearch: title.lowercased(), isPlayable: true))
        if let slug {
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://x/\(key).mp4", format: "mp4",
                sourceSlug: slug, rank: 0, engineRaw: "avPlayer"))
        }
    }

    private func makeService(
        seed: (ModelContext) -> Void
    ) throws -> RelatedFilmsService {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seed(context)
        try context.save()
        return RelatedFilmsService(container: container)
    }

    private var target: RelatedTargetV2 {
        RelatedTargetV2(key: "self", kind: "movies", group: "Action", year: 2000)
    }

    @Test func computeFindsRelatedAndHonoursVisibility() async throws {
        let service = try makeService { context in
            film(context, "self", "Self Film", group: "Action", slug: "on")
            film(context, "kin", "Kin Film", group: "Action", slug: "on")
            film(context, "off", "Off Film", group: "Action", slug: "off")
            film(context, "bare", "Bare Film", group: "Action", slug: nil)
        }
        let result = await service.related(
            target: target, enabledSourceIds: ["on"],
            tmdbKeys: ["off", "bare", "missing"])
        // Related: the same-group film from a switched-on
        // source. The switched-off film and the sourceless
        // film are invisible, so they are neither related
        // nor TMDB matches.
        #expect(result.related.map(\.key) == ["kin"])
        #expect(result.matchesByKey.isEmpty)
    }

    @Test func tmdbMatchIsReturnedForVisibleFilm() async throws {
        let service = try makeService { context in
            film(context, "self", "Self Film", group: "Action", slug: "on")
            film(context, "wanted", "Wanted Film", group: "Drama", slug: "on")
        }
        let result = await service.related(
            target: target, enabledSourceIds: ["on"], tmdbKeys: ["wanted"])
        #expect(result.matchesByKey["wanted"]?.title == "Wanted Film")
        // The two collections are independent: "Wanted" is
        // ALSO related (different group, but the same year
        // is within a decade), and the target itself never
        // appears in either.
        #expect(result.related.map(\.key) == ["wanted"])
        #expect(result.matchesByKey["self"] == nil)
    }

    @Test func sluglessSourceStaysVisible() async throws {
        let service = try makeService { context in
            film(context, "self", "Self Film", group: "Action", slug: "on")
            film(context, "local", "Local Film", group: "Action", slug: "")
        }
        // The enabled set names an unrelated source; the
        // slugless film is visible anyway (v1's rule: no
        // source to check it against).
        let result = await service.related(
            target: target, enabledSourceIds: ["something-else"],
            tmdbKeys: [])
        #expect(result.related.map(\.key) == ["local"])
    }

    @Test func relatedOrderIsKeyOrderAndKindIsRespected() async throws {
        let service = try makeService { context in
            film(context, "self", "Self Film", group: "Action", slug: "on")
            film(context, "zeta-kin", "Zeta Kin", group: "Action", slug: "on")
            film(context, "alpha-kin", "Alpha Kin", group: "Action", slug: "on")
            film(context, "series-kin", "Series Kin", group: "Action",
                 kind: "tv", slug: "on")
        }
        let result = await service.related(
            target: target, enabledSourceIds: ["on"], tmdbKeys: [])
        // Key order (the pass's sort), not title order; the
        // same-group TV entry is excluded by kind.
        #expect(result.related.map(\.key) == ["alpha-kin", "zeta-kin"])
    }
}
