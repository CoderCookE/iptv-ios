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

    // MARK: Version 2 (Dec 11, 2026: the word forms,
    // 1x04, separator bare Episode N - and the shapes
    // that must stay out)

    @Test func wordFormsGroupWithTheSForm() {
        let anchor = ShowIdentityV2.episode(title: "Great Show S01 E04")
        for title in [
            "Great Show Season 1 Episode 4",
            "Great Show Season 01, Episode 04",
            "Great Show Season 1 Ep. 4",
            "Great Show Season 1 E04",
            "Great Show S1 Ep 4",
            "Great Show S01EP04",
            "Great Show S01.E04",
            "Great Show S01_E04",
        ] {
            let parsed = ShowIdentityV2.episode(title: title)
            #expect(parsed?.showTitle == "Great Show", "\(title)")
            #expect(parsed?.season == 1, "\(title)")
            #expect(parsed?.episode == 4, "\(title)")
            #expect(parsed?.showKey == anchor?.showKey, "\(title)")
        }
        #expect(ShowIdentityV2.episode(
            title: "Great Show Season 01, Episode 02 - Next")?.episodeTitle
            == "Next")
        // Spelled specials are still season 0.
        #expect(ShowIdentityV2.episode(
            title: "Great Show Season 0 Episode 1")?.season == 0)
        #expect(ShowIdentityV2.version == 2)
    }

    @Test func xFormGroupsAndResolutionsCannot() {
        let parsed = ShowIdentityV2.episode(title: "Great Show 1x04 - Pilot")
        #expect(parsed?.showTitle == "Great Show")
        #expect(parsed?.season == 1)
        #expect(parsed?.episode == 4)
        #expect(parsed?.episodeTitle == "Pilot")
        #expect(parsed?.showKey
            == ShowIdentityV2.episode(title: "Great Show S01 E09")?.showKey)
        #expect(ShowIdentityV2.episode(title: "Great Show 12x105")?.episode == 105)
        #expect(ShowIdentityV2.episode(title: "The 100 1x04")?.showTitle == "The 100")
        #expect(ShowIdentityV2.episode(title: "9-1-1 2x03")?.showTitle == "9-1-1")
        #expect(ShowIdentityV2.episode(title: "Great Show 0x01")?.season == 0)
        // The S form outranks decoration later in the title.
        #expect(ShowIdentityV2.episode(
            title: "Great Show S01E01 1920x1080")?.episode == 1)
    }

    @Test func bareEpisodeOnlyBehindASeparator() {
        let parsed = ShowIdentityV2.episode(
            title: "Great Show - Episode 5 - The One")
        #expect(parsed?.showTitle == "Great Show")
        #expect(parsed?.season == 1)
        #expect(parsed?.episode == 5)
        #expect(parsed?.episodeTitle == "The One")
        #expect(ShowIdentityV2.episode(
            title: "Great Show: Episode 05")?.episode == 5)
        // Absolute anime numbering, when the panel says
        // the word.
        #expect(ShowIdentityV2.episode(
            title: "Great Show - Episode 105")?.episode == 105)
    }

    @Test func versionTwoFalsePositivesStayTheirOwnCard() {
        for title in [
            // Resolutions and ratios wear the 1x04 shape.
            "Great Show 1920x1080", "Great Show 1280x720",
            "Great Show 3840x2160", "Great Show 16x9",
            "Great Show 4x4", "Great Show 24x7", "Great Show 1x4",
            "Great Show 99x01", "Flex1x01",
            // 24/7 rows, years, sequels, dates.
            "24/7 Great Show", "Great Show (2024)", "Big Film 2",
            "Great Show 2024.01.15", "Great Show Season 2024 Episode 1",
            // Episode in a movie title, and the space-only
            // shape generally.
            "Star Wars Episode 4", "Great Show Episode 5",
            "Great Show - Ep 5",
            // A season with no episode is a box set; a bare
            // number or E04 is not evidence enough.
            "Great Show Season 1", "Season 1", "Great Show - 105",
            "Great Show E04", "Great Show Part 1", "Seasons of Love",
        ] {
            #expect(ShowIdentityV2.episode(title: title) == nil, "\(title)")
        }
    }
}
