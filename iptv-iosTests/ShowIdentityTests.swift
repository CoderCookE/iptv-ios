// ShowIdentityTests.swift
//
// Series grouping slice one (Eric, Dec 10, 2026): the
// identity rule over the title shapes panels actually
// write. Written, not run - no Xcode here.

import Foundation
import Testing
@testable import iptv_ios

@Suite struct ShowIdentityTests {

    @Test func spacedAndContiguousMarkersAreOneShow() {
        // Eric's catalog writes the spaced form; the merge
        // key's marker never read it.
        let spaced = ShowIdentityV2.episode(title: "Great Show S01 E04")
        let tight = ShowIdentityV2.episode(title: "Great Show S01E05")
        #expect(spaced?.showTitle == "Great Show")
        #expect(spaced?.season == 1)
        #expect(spaced?.episode == 4)
        #expect(spaced?.label == "S01 E04")
        #expect(spaced?.showKey == tight?.showKey)
    }

    @Test func separatorsEpisodeTitlesYearsAndQuality() {
        let dashed = ShowIdentityV2.episode(
            title: "Great Show - S02E03 - The Reckoning")
        #expect(dashed?.showTitle == "Great Show")
        #expect(dashed?.episodeTitle == "The Reckoning")

        let yeared = ShowIdentityV2.episode(title: "Great Show (2020) S01 E01")
        #expect(yeared?.showTitle == "Great Show")
        #expect(yeared?.year == 2020)
        // A remake with a year is a different show.
        let remake = ShowIdentityV2.episode(title: "Great Show (2024) S01 E01")
        #expect(yeared?.showKey != remake?.showKey)
        // The row's own year wins over the prefix's.
        #expect(ShowIdentityV2.episode(
            title: "Great Show (2020) S01 E01", storedYear: 2019)?.year == 2019)

        let quality = ShowIdentityV2.episode(title: "Great Show 4K S01 E02")
        #expect(quality?.showTitle == "Great Show")
        #expect(ShowIdentityV2.droppingQuality("Big Film 2160p HEVC") == "Big Film")
        #expect(ShowIdentityV2.droppingQuality("HD") == "")
    }

    @Test func noMarkerNoGuess() {
        #expect(ShowIdentityV2.episode(title: "Great Show Special") == nil)
        #expect(ShowIdentityV2.episode(title: "Episode 4") == nil)
        // A marker shape inside a word is that word.
        #expect(ShowIdentityV2.episode(title: "Class01e04room") == nil)
        #expect(ShowIdentityV2.episode(title: "S01 E04") == nil)
    }
}
