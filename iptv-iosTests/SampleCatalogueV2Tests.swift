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
        // 41 verified playlists + the ten known On Demand.
        #expect(SampleCatalogueV2.playlists.count == 41)
        #expect(all.count == 51)
    }

    @Test("Adult is its own group; every group has rows")
    func groups() {
        for group in SampleGroupV2.allCases {
            #expect(!SampleCatalogueV2.entries(in: group).isEmpty)
        }
        #expect(SampleCatalogueV2.entries(in: .adult).allSatisfy {
            $0.category == "Adult"
        })
        #expect(SampleCatalogueV2.all.filter { $0.group != .adult }
            .allSatisfy { $0.category != "Adult" })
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
}
