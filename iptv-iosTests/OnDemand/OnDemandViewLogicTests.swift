// OnDemandViewLogicTests.swift
//
// Milestone 5 of the rebuild (docs/REBUILD.md B.7):
// On Demand's pure view logic —
//
//   - RailFreezeV2: the frozen value changes ONLY at
//     an explicit refresh (a boundary); data changing
//     underneath does not move it; invalidate drops it.
//   - The rail builders: genre rails in canonical
//     order over the STORED genreKeys, decade rails at
//     the >= 4 threshold newest first, Newly added
//     capped at 20 in year-desc / title-asc order.
//   - The two-key split: search text moves the full
//     key only, never the catalog key.
//   - Continue Watching: newest first, progress
//     clamped, time-left label from the remaining
//     duration.
//   - Detail badges: year / duration / the honesty
//     badges (WEBM only, no playable source).

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct OnDemandViewLogicTests {

    private func row(
        _ key: String, title: String, year: Int = 2000, kind: String = "movies",
        genres: String = "", durationSec: Int = 0,
        isPlayable: Bool = true, isWebmOnly: Bool = false
    ) -> FilmRow {
        // FilmRow's only init is the conversion from a
        // FilmV2 record (FilmCatalogService.swift), so the
        // fixture builds the record with the same values
        // and converts — the row copies the record's
        // fields 1:1.
        FilmRow(FilmV2(
            key: key, title: title, year: year, group: "", durationSec: durationSec,
            posterURL: "", kind: kind, genreKeys: genres, nameSearch: title.lowercased(),
            isPlayable: isPlayable, isWebmOnly: isWebmOnly, primaryURL: "",
            primaryFormat: "", fetchedAt: Date(timeIntervalSince1970: 0)))
    }

    // MARK: - RailFreeze

    @Test func railFreezeChangesOnlyAtARefresh() {
        var freeze = RailFreezeV2<[String]>()
        #expect(freeze.current == nil)
        var data = ["a"]
        freeze.refresh { data }
        #expect(freeze.current == ["a"])
        // The data moves; the frozen value does not.
        data = ["a", "b"]
        #expect(freeze.current == ["a"])
        freeze.refresh { data }
        #expect(freeze.current == ["a", "b"])
        freeze.invalidate()
        #expect(freeze.current == nil)
    }

    // MARK: - Rail builders

    @Test func genreRailsUseCanonicalOrderAndStoredKeys() {
        let rows = [
            row("k1", title: "Beta", genres: ";Drama;Action;"),
            row("k2", title: "Alpha", genres: ";Action;"),
            row("k3", title: "Gamma", genres: ";Comedy;"),
            row("k4", title: "Delta", genres: ";NotAGenre;"),
            row("k5", title: "Epsilon", genres: ""),
        ]
        let rails = OnDemandRailBuilderV2.genreRails(rows: rows)
        // Canonical order: Action before Comedy before
        // Drama, whatever order the rows arrived in.
        #expect(rails.map(\.title) == ["Action", "Comedy", "Drama"])
        #expect(rails[0].rows.map(\.title) == ["Alpha", "Beta"])
        // The rail id is the bare genre name — the string
        // HiddenRailSet stores for the per-rail toggle.
        #expect(rails[0].id == "Action")
        // The non-canonical genre and the genre-less row
        // earn no rail.
        #expect(!rails.flatMap(\.rows).contains { $0.key == "k4" })
    }

    @Test func decadeRailsNeedFourTitlesAndRunNewestFirst() {
        var rows: [FilmRow] = []
        for i in 0..<4 { rows.append(row("n\(i)", title: "Nineties \(i)", year: 1990 + i)) }
        for i in 0..<3 { rows.append(row("e\(i)", title: "Eighties \(i)", year: 1980 + i)) }
        for i in 0..<5 { rows.append(row("t\(i)", title: "Tens \(i)", year: 2010 + i)) }
        rows.append(row("u", title: "Undated", year: 0))
        let rails = OnDemandRailBuilderV2.decadeRails(rows: rows)
        #expect(rails.map(\.title) == ["2010s", "1990s"])
        #expect(rails[1].rows.count == 4)
    }

    @Test func newlyAddedIsYearDescTitleAscCappedAtTwenty() {
        var rows: [FilmRow] = (0..<25).map {
            row("k\($0)", title: "Film \($0)", year: 2020)
        }
        rows.append(row("old", title: "Aardvark", year: 1999))
        let added = OnDemandRailBuilderV2.newlyAdded(rows: rows)
        #expect(added.count == 20)
        #expect(added.allSatisfy { $0.year == 2020 })
        #expect(added.first?.title == "Film 0")
    }

    // MARK: - The two-key split

    @Test func searchMovesOnlyTheFullKey() {
        let filter = FilmLoadFilterV2(
            sourceIds: ["vod1"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
        let plain = OnDemandKeysV2(filter: filter, searchText: "")
        let searched = OnDemandKeysV2(filter: filter, searchText: "gladiator")
        #expect(plain.catalog == searched.catalog)
        #expect(plain.full != searched.full)
        #expect(plain.catalog == filter.signature)
    }

    // MARK: - Continue Watching

    @Test func continueWatchingOrdersNewestFirstAndLabelsTimeLeft() {
        let older = ResumeSnapshotV2(
            key: "a", title: "A", year: 2000, posterURL: "", group: "",
            positionSeconds: 600, durationSeconds: 3600,
            updatedAt: Date(timeIntervalSince1970: 100))
        let newer = ResumeSnapshotV2(
            key: "b", title: "B", year: 2001, posterURL: "", group: "",
            positionSeconds: 5400, durationSeconds: 5400,
            updatedAt: Date(timeIntervalSince1970: 200))
        let entries = ContinueWatchingBuilderV2.entries([older, newer])
        #expect(entries.map(\.key) == ["b", "a"])
        #expect(abs(entries[1].progress - (600.0 / 3600.0)) < 0.0001)
        #expect(entries[1].timeLeftLabel == "50m left")
        // Finished: no time-left label.
        #expect(entries[0].timeLeftLabel == nil)
        // Over-run progress clamps.
        let over = ResumeSnapshotV2(
            key: "c", title: "C", year: 2000, posterURL: "", group: "",
            positionSeconds: 9999, durationSeconds: 100,
            updatedAt: Date(timeIntervalSince1970: 0))
        #expect(over.progress == 1)
    }

    // MARK: - Formatting and detail

    @Test func durationLabels() {
        #expect(OnDemandFormatV2.durationLabel(seconds: 0) == nil)
        #expect(OnDemandFormatV2.durationLabel(seconds: -5) == nil)
        #expect(OnDemandFormatV2.durationLabel(seconds: 47 * 60) == "47m")
        #expect(OnDemandFormatV2.durationLabel(seconds: 3600) == "1h")
        #expect(OnDemandFormatV2.durationLabel(seconds: 7500) == "2h 5m")
        #expect(OnDemandFormatV2.durationLabel(seconds: 30) == "1m")
    }

    @Test func detailBadgesStatePlayabilityHonestly() {
        let normal = row("k", title: "T", year: 2008, durationSec: 5400)
        #expect(FilmDetailLogicV2.badges(for: normal) == ["2008", "1h 30m"])
        let webm = row("k", title: "T", year: 0, isPlayable: true, isWebmOnly: true)
        #expect(FilmDetailLogicV2.badges(for: webm) == ["WEBM only"])
        let dead = row("k", title: "T", year: 0, isPlayable: false)
        #expect(FilmDetailLogicV2.badges(for: dead) == ["No playable source"])
        // FilmSourceRow's only init is the conversion
        // from a FilmSourceV2 record; the record derives
        // its id as "\(filmKey)#\(url)" — "k#u", the id
        // this fixture means.
        let source = FilmSourceRow(FilmSourceV2(
            filmKey: "k", url: "u", format: "mkv", sourceSlug: "vod1",
            posterURL: "", durationSec: 0, userAgent: "", referer: "", rank: 0,
            engineRaw: ""))
        #expect(FilmDetailLogicV2.sourceBadge(for: source) == "MKV")
    }

    @Test func browseWindowNeverCrossesItsCeiling() {
        #expect(OnDemandWindowV2.canAppend(heldCount: 1200, hasMore: true))
        #expect(!OnDemandWindowV2.canAppend(heldCount: 6000, hasMore: true))
        #expect(!OnDemandWindowV2.canAppend(heldCount: 10, hasMore: false))
        #expect(OnDemandWindowV2.atCap(heldCount: 6000, hasMore: true))
        #expect(!OnDemandWindowV2.atCap(heldCount: 6000, hasMore: false))
        #expect(OnDemandWindowV2.appendLimit(heldCount: 1200) == 600)
        #expect(OnDemandWindowV2.appendLimit(heldCount: 5800) == 200)
        #expect(OnDemandWindowV2.appendLimit(heldCount: 6000) == 0)
        #expect(OnDemandWindowV2.appendLimit(
            heldCount: 2980, pageSize: 60,
            maxHeld: OnDemandWindowV2.tvMaxHeld) == 20)
    }
}
