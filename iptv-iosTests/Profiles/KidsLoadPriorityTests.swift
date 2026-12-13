// KidsLoadPriorityTests.swift
//
// Dec 13, 2026, Eric: "in a kids profile, we should
// probably also prioritize loading data for things
// that are actually enabled?" - and, on the same build,
// "My kids profile looks like it just has 'loading your
// library' forever" (Paige: 2 titles approved, 0
// channels).
//
// The forever-loading cause, pinned here: the film
// catalog's page and rail scan walked the WHOLE store
// in title order, fence-checking each row in Swift, so
// a kid whose fence admits a handful of rows could not
// reach "exhausted" until the walk crossed every one of
// ~1.17M rows - the loading state effectively never
// settled. The kids path now fetches the fence's
// candidate set directly (approved keys by key,
// ceiling candidates by their certification stamp) and
// settles from that, however large the store behind it.
//
// Also pinned: the priority rules (guide-fetch gate,
// admitted-first claim ordering) use the SAME
// KidsRestrictionV2 / approved keys the fence enforces,
// and a standard profile's ordering is untouched.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct KidsLoadPriorityTests {

    // MARK: - Guide fetch gate

    @Test func approvedSlugsComeFromTheFencesOwnKeys() {
        let slugs = KidsLoadPriorityV2.approvedSlugs(approvedChannelKeys: [
            "panel-a|chan1", "panel-a|chan2", "panel-b|chan9", "nokey"])
        #expect(slugs == ["panel-a", "panel-b"])
    }

    @Test func kidsGuideFetchOnlyForApprovedSources() {
        let approved: Set<String> = ["panel-a"]
        #expect(KidsLoadPriorityV2.guideFetchAllowed(
            isKids: true, slug: "panel-a", approvedSlugs: approved))
        #expect(!KidsLoadPriorityV2.guideFetchAllowed(
            isKids: true, slug: "panel-b", approvedSlugs: approved))
        // A kid with no approved channels fetches nothing
        // on the session's own initiative.
        #expect(!KidsLoadPriorityV2.guideFetchAllowed(
            isKids: true, slug: "panel-a", approvedSlugs: []))
        // Standard sessions are never gated.
        #expect(KidsLoadPriorityV2.guideFetchAllowed(
            isKids: false, slug: "panel-b", approvedSlugs: []))
    }

    // MARK: - Claim ordering

    @Test func prioritizedIsStableAdmittedFirstAndCapped() {
        let items = ["a", "b", "c", "d", "e"]
        let ordered = KidsLoadPriorityV2.prioritized(
            items, cap: 3, admitted: { $0 == "d" || $0 == "b" })
        #expect(ordered == ["b", "d", "a"])
        // Everyone admitted = the input's own prefix:
        // a standard session's scan order is unchanged.
        #expect(KidsLoadPriorityV2.prioritized(
            items, cap: 3, admitted: { _ in true }) == ["a", "b", "c"])
        // Nobody admitted = the input's own prefix too.
        #expect(KidsLoadPriorityV2.prioritized(
            items, cap: 2, admitted: { _ in false }) == ["a", "b"])
        #expect(KidsLoadPriorityV2.prioritized(
            items, cap: 0, admitted: { _ in true }).isEmpty)
    }

    @Test func prioritizedAdmissionIsTheFencesOwnRule() {
        // One restriction object decides both what the
        // kid sees and what enrichment claims first:
        // approved leads, a ceiling-admitted title next,
        // a hidden title and an unrated one trail.
        let restriction = KidsRestrictionV2(
            isKids: true,
            approvedFilmKeys: ["approved"],
            approvedChannelKeys: [],
            hiddenFilmKeys: ["hidden"],
            movieCeiling: "PG", tvCeiling: "")
        let candidates: [(key: String, cert: String)] = [
            ("unrated", ""), ("ceiling", "PG"),
            ("hidden", "G"), ("approved", "R")]
        let ordered = KidsLoadPriorityV2.prioritized(
            candidates, cap: 4,
            admitted: {
                restriction.allowsFilm(
                    $0.key, showKey: "", kind: "movies",
                    certification: $0.cert)
            })
        #expect(ordered.map(\.key) == ["ceiling", "approved", "unrated", "hidden"])
    }

    // MARK: - The pad's metrics

    @Test func pinPadMetricsAreOneConsistentGrid() {
        #expect(PinPadMetricsV2.keyWidth > 0)
        #expect(PinPadMetricsV2.keyHeight > 0)
        #expect(PinPadMetricsV2.submitWidth
            == PinPadMetricsV2.keyWidth * 3 + PinPadMetricsV2.spacing * 2)
    }

    // MARK: - Settling: the forever-loading regression

    private func makeStore(
        unapprovedCount: Int, approvedKeys: [String],
        ceiling: (key: String, cert: String)? = nil
    ) throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func film(_ key: String, _ title: String, cert: String = "") {
            let row = FilmV2(
                key: key, title: title, year: 2000, group: "Movies",
                kind: "movies", nameSearch: title.lowercased(),
                isPlayable: true, isWebmOnly: false,
                primaryURL: "https://files.example/\(key).mp4",
                primaryFormat: "mp4")
            row.usCertification = cert
            context.insert(row)
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://files.example/\(key).mp4",
                format: "mp4", sourceSlug: "v1", rank: 0,
                engineRaw: "avPlayer"))
        }
        for index in 0..<unapprovedCount {
            film("u\(index)", "Unapproved \(String(format: "%04d", index))")
        }
        for key in approvedKeys { film(key, "Approved \(key)") }
        if let ceiling { film(ceiling.key, "Ceiling \(ceiling.key)", cert: ceiling.cert) }
        try context.save()
        return container
    }

    private func kidFilter(
        approved: [String], movieCeiling: String = ""
    ) -> FilmLoadFilterV2 {
        var filter = FilmLoadFilterV2(
            sourceIds: ["v1"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true,
            adultVisible: false)
        filter.kidsRestriction = KidsRestrictionV2(
            isKids: true,
            approvedFilmKeys: Set(approved),
            approvedChannelKeys: [],
            hiddenFilmKeys: [],
            movieCeiling: movieCeiling, tvCeiling: "")
        return filter
    }

    @Test func kidWithTwoApprovedTitlesSettlesWithExactlyThoseTwo() async throws {
        // 300 unapproved rows stand in for the million:
        // the point is the slice answers from the fence's
        // candidates, not from crossing the store - it is
        // exhausted with a page nowhere near full.
        let container = try makeStore(
            unapprovedCount: 300, approvedKeys: ["a", "b"])
        let service = FilmCatalogService(container: container)
        let slice = await service.page(
            filter: kidFilter(approved: ["a", "b"]), offset: 0, limit: 60)
        #expect(Set(slice.keys) == ["a", "b"])
        #expect(slice.isExhausted)
        // The rails settle from the same candidates.
        let scan = await service.railScan(
            filter: kidFilter(approved: ["a", "b"]))
        #expect(scan.totalCount == 2)
    }

    @Test func kidWithNothingApprovedSettlesEmpty() async throws {
        let container = try makeStore(unapprovedCount: 50, approvedKeys: [])
        let service = FilmCatalogService(container: container)
        let slice = await service.page(
            filter: kidFilter(approved: []), offset: 0, limit: 60)
        #expect(slice.keys.isEmpty)
        #expect(slice.isExhausted)
    }

    @Test func unapprovingFromTheContentScreenTakesEffectOnTheNextRead() async throws {
        // The Content screen's remove path is the same
        // toggle the rows call; the fence is row-derived,
        // so the very next catalog read under a filter
        // built from the kid's row must already exclude
        // the removed title - no restart, no stale list.
        let container = try makeStore(unapprovedCount: 20, approvedKeys: ["a"])
        let context = ModelContext(container)
        let kid = ViewingProfileV2(name: "Paige")
        var kidSettings = ProfileSettings()
        kidSettings.kind = .kids
        kidSettings.approvedFilmKeys = ["a"]
        kid.settings = kidSettings
        context.insert(kid)
        try context.save()
        let service = FilmCatalogService(container: container)
        let before = await service.page(
            filter: kidFilter(approved: ["a"]), offset: 0, limit: 60)
        #expect(before.keys == ["a"])
        KidsApprovalV2.toggle(
            key: "a", isFilm: true, profile: kid, context: context)
        #expect(kid.settings.approvedFilmKeys.isEmpty)
        var filter = kidFilter(approved: [])
        filter.kidsRestriction = KidsRestrictionV2.from(settings: kid.settings)
        let after = await service.page(filter: filter, offset: 0, limit: 60)
        #expect(after.keys.isEmpty)
        #expect(after.isExhausted)
    }

    @Test func ceilingAdmittedTitlesSettleBesideApprovedOnes() async throws {
        let container = try makeStore(
            unapprovedCount: 120, approvedKeys: ["a"],
            ceiling: (key: "c", cert: "PG"))
        let service = FilmCatalogService(container: container)
        let slice = await service.page(
            filter: kidFilter(approved: ["a"], movieCeiling: "PG"),
            offset: 0, limit: 60)
        #expect(Set(slice.keys) == ["a", "c"])
        #expect(slice.isExhausted)
    }
}
