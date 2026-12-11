// SampleCatalogueV2Tests.swift
//
// M11d: every web-app source in the sample list.
// Pinned — slug and id uniqueness, the existing three
// samples keeping their identities, groups (adult on
// its own, never seeded), presence by address as well
// as slug, and idempotent loading.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite("Sample catalogue")
struct SampleCatalogueV2Tests {
    @Test("Unique ids and slugs; the original three keep theirs")
    func uniqueness() {
        let all = SampleCatalogueV2.all
        #expect(Set(all.map(\.id)).count == all.count)
        let slugs = all.filter(\.isPlaylist).map(\.slug)
        #expect(Set(slugs).count == slugs.count)
        #expect(!slugs.contains(""))
        #expect(all.first { $0.id == "freetv" }?.slug == SampleSeedV2.livePlaylistSlug)
        #expect(all.first { $0.id == "plutous" }?.slug == SampleSeedV2.plutoPlaylistSlug)
        #expect(all.first { $0.id == "ia-feature" }?.knownSourceId == "ia-feature")
        // 42 playlists + the ten known On Demand. Was 41/51
        // until Eric's own a5ac9d8d added the IPTV XXX live
        // sample (sample-iptvxxx) to the adult group.
        #expect(SampleCatalogueV2.playlists.count == 42)
        #expect(all.count == 52)
        let iptvxxx = all.first { $0.id == "iptvxxx" }
        #expect(iptvxxx?.slug == "sample-iptvxxx")
        #expect(iptvxxx?.group == .adult)
        #expect(iptvxxx?.category == SampleCatalogueV2.adultCategoryName)
        #expect(iptvxxx?.kindRaw == "live")
    }

    @Test("Adult is its own group; every group has rows")
    func groups() {
        for group in SampleGroupV2.allCases {
            #expect(!SampleCatalogueV2.entries(in: group).isEmpty)
        }
        #expect(SampleCatalogueV2.entries(in: .adult).allSatisfy {
            $0.category == SampleCatalogueV2.adultCategoryName
        })
        #expect(SampleCatalogueV2.all.filter { $0.group != .adult }
            .allSatisfy { $0.category != SampleCatalogueV2.adultCategoryName })
    }

    @Test("Presence by slug, by address, and by either Archive id")
    func presence() {
        let pluto = SampleCatalogueV2.all.first { $0.id == "plutous" }!
        #expect(pluto.isPresent(playlistSlugs: ["sample-pluto"],
                                playlistURLs: [], sourceIds: []))
        // A config import under the web id still counts.
        #expect(pluto.isPresent(playlistSlugs: ["plutous"],
                                playlistURLs: [pluto.url], sourceIds: []))
        #expect(!pluto.isPresent(playlistSlugs: [], playlistURLs: [], sourceIds: []))
        let archive = SampleCatalogueV2.all.first { $0.id == "ia-feature" }!
        #expect(archive.isPresent(playlistSlugs: [], playlistURLs: [],
                                  sourceIds: [SampleSeedV2.archiveSourceId]))
        #expect(archive.isPresent(playlistSlugs: [], playlistURLs: [],
                                  sourceIds: ["ia-feature"]))
    }

    @Test("Loading one row is idempotent and touches nothing else")
    func idempotent() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)
        let roku = SampleCatalogueV2.all.first { $0.id == "roku" }!
        #expect(await service.loadCatalogue(roku) == .inserted)
        #expect(await service.loadCatalogue(roku) == .alreadyPresent)
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(rows.count == 1)
        #expect(rows.first?.epgURL.isEmpty == false)
        let nasa = SampleCatalogueV2.all.first { $0.id == "nasa" }!
        #expect(await service.loadCatalogue(nasa) == .inserted)
        #expect(await service.loadCatalogue(nasa) == .alreadyPresent)
    }

    // Dec 10, 2026 parity (Eric: the Apple TV should have
    // the same sample behavior as iOS). There is one
    // catalogue and one seed service, in the shared
    // sources with no platform gate - the TV views and the
    // iPhone views both read SampleCatalogueV2.all and both
    // launch paths call seedIfEmpty - so parity is by
    // construction; these pin the construction so a future
    // platform fork has to break a test to exist.

    @Test("Parity: 52 rows, four groups, Archive films included, adult XXX")
    func parityCatalogue() {
        #expect(SampleGroupV2.allCases == [.fast, .aggregators, .onDemand, .adult])
        #expect(SampleGroupV2.allCases.map { SampleCatalogueV2.entries(in: $0).count }
                .reduce(0, +) == 52) // 51 + Eric's sample-iptvxxx (a5ac9d8d)
        #expect(SampleGroupV2.adult.title == "XXX Adult (18+)")
        // The 30,758-film Archive collection is offered on
        // both platforms; no tvOS exception exists.
        let archive = SampleCatalogueV2.entries(in: .onDemand)
            .first { $0.id == "ia-feature" }
        #expect(archive != nil)
        // Every playlist row that publishes a guide carries
        // its address into the row, whichever platform loads it.
        #expect(SampleCatalogueV2.all.first { $0.id == "plutous" }?.epgURL
                == SampleSeedV2.plutoEpgURL)
        #expect(SampleCatalogueV2.playlists.filter { !$0.epgURL.isEmpty }
            .allSatisfy { !$0.epgLabel.isEmpty })
        // Adult rename healing is shared too.
        #expect(SampleCatalogueV2.healedCategory(slug: "sample-adult", stored: "Adult")
                == "XXX Adult")
        #expect(SampleCatalogueV2.healedCategory(slug: "user-panel", stored: "Adult")
                == "Adult")
    }

    @Test("Parity: an empty store seeds Free-TV + Archive, once, either platform")
    func paritySeed() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)
        #expect(await service.seedIfEmpty().seeded)
        #expect(await service.seedIfEmpty().seeded == false)
        let context = ModelContext(container)
        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(playlists.map(\.slug) == [SampleSeedV2.livePlaylistSlug])
        #expect(sources.map(\.id) == [SampleSeedV2.archiveSourceId])
        #expect(sources.first?.collection == "feature_films")
        // Nothing adult, nothing else, ever auto-loads.
        #expect(playlists.allSatisfy { $0.category != "XXX Adult" })
        // The empty-state pair after the seed is a strict no-op.
        let again = await service.loadSamples()
        #expect(again.livePlaylist == .alreadyPresent)
        #expect(again.archiveSource == .alreadyPresent)
    }

    @Test("Kids: samples present change nothing - approved-only still wins")
    func kidsWithSamples() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)
        _ = await service.seedIfEmpty()
        let adult = SampleCatalogueV2.entries(in: .adult)[0]
        #expect(await service.loadCatalogue(adult) == .inserted)
        // Nothing approved = nothing allowed, sample keys
        // included; one approved key allows exactly that key.
        let none = KidsRestrictionV2(isKids: true)
        #expect(!none.allowsChannel("sample-freetv|any"))
        #expect(!none.allowsChannel("sample-adult|any"))
        #expect(!none.allowsFilm("sample-ia-feature-films|any"))
        let one = KidsRestrictionV2(
            isKids: true, approvedFilmKeys: ["film-a"],
            approvedChannelKeys: ["chan-a"])
        #expect(one.allowsChannel("chan-a"))
        #expect(!one.allowsChannel("chan-b"))
        #expect(one.allowsFilm("film-a"))
        // The filters both platforms build carry it, and
        // adult stays locked off whatever the toggle says.
        var guide = GuideFilterV2()
        guide.kidsRestriction = none
        #expect(guide.kidsRestriction.isKids)
        #expect(!ProfileKindV2.effectiveAdultVisible(
            setting: true, kindRaw: ProfileKindV2.kids.rawValue))
    }
}
