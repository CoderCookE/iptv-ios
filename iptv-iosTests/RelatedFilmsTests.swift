// RelatedFilmsTests.swift
//
// Tests for the film detail's related-films computation
// (RelatedFilms.swift): the pure rule keeps the exact
// semantics the detail used to run inside body (same
// group, or within a decade, same kind, never itself),
// and the store computes it over light values on a
// background context, honouring source visibility.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

struct RelatedFilmsRuleTests {

    private func candidate(_ key: String, group: String, year: Int) -> RelatedFilmValue {
        RelatedFilmValue(key: key, title: key, year: year, group: group, posterURL: "")
    }

    private var target: RelatedTargetValue {
        RelatedTargetValue(key: "self", kind: "movies", group: "Action", year: 2000)
    }

    @Test func sameGroupIsRelated() {
        #expect(RelatedFilms.isRelated(candidate("a", group: "Action", year: 1970), kind: "movies", to: target))
    }

    @Test func neighbouringDecadeIsRelated() {
        #expect(RelatedFilms.isRelated(candidate("a", group: "Drama", year: 2009), kind: "movies", to: target))
        #expect(RelatedFilms.isRelated(candidate("a", group: "Drama", year: 1990), kind: "movies", to: target))
    }

    @Test func farDecadeAndDifferentGroupIsNotRelated() {
        #expect(!RelatedFilms.isRelated(candidate("a", group: "Drama", year: 1989), kind: "movies", to: target))
    }

    @Test func decadeRuleNeedsBothYears() {
        let yearless = RelatedTargetValue(key: "self", kind: "movies", group: "Action", year: 0)
        #expect(!RelatedFilms.isRelated(candidate("a", group: "Drama", year: 2000), kind: "movies", to: yearless))
        #expect(!RelatedFilms.isRelated(candidate("a", group: "Drama", year: 0), kind: "movies", to: target))
    }

    @Test func kindMustMatchAndSelfIsExcluded() {
        #expect(!RelatedFilms.isRelated(candidate("a", group: "Action", year: 2000), kind: "tv", to: target))
        #expect(!RelatedFilms.isRelated(candidate("self", group: "Action", year: 2000), kind: "movies", to: target))
    }
}

@MainActor
struct RelatedFilmsStoreTests {

    private func film(_ key: String, _ title: String, group: String, slug: String) -> VodFilm {
        let source = VodFilmSource(url: "https://x/\(key).mp4", format: "mp4", playlistSlug: slug)
        return VodFilm(
            key: key, title: title, year: 2000, group: group,
            fileURL: source.url, format: "mp4",
            sources: [source], sourcesJSON: VodFilmCoding.encode([source]))
    }

    @Test func computeFindsRelatedAndMatchesOffMain() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: VodFilm.self, configurations: config)
        let context = ModelContext(container)
        context.insert(film("self", "Self Film", group: "Action", slug: "on"))
        context.insert(film("kin", "Kin Film", group: "Action", slug: "on"))
        context.insert(film("off", "Off Film", group: "Action", slug: "off"))
        try context.save()

        let store = RelatedFilmsStores.store(for: container)
        let result = await store.compute(
            target: RelatedTargetValue(key: "self", kind: "movies", group: "Action", year: 2000),
            enabledSourceIds: ["on"],
            tmdbKeys: ["off", "missing"])

        // Related: the same-group film from a switched-on
        // source. The switched-off film is invisible, so it
        // is neither related nor a TMDB match.
        #expect(result.related.map(\.key) == ["kin"])
        #expect(result.matchesByKey.isEmpty)
        #expect(result.ranOnMainThread == false)
    }

    @Test func tmdbMatchIsReturnedForVisibleFilm() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: VodFilm.self, configurations: config)
        let context = ModelContext(container)
        context.insert(film("self", "Self Film", group: "Action", slug: "on"))
        context.insert(film("wanted", "Wanted Film", group: "Drama", slug: "on"))
        try context.save()

        let store = RelatedFilmsStores.store(for: container)
        let result = await store.compute(
            target: RelatedTargetValue(key: "self", kind: "movies", group: "Action", year: 2000),
            enabledSourceIds: ["on"],
            tmdbKeys: ["wanted"])
        #expect(result.matchesByKey["wanted"]?.title == "Wanted Film")
        #expect(result.ranOnMainThread == false)
    }
}
