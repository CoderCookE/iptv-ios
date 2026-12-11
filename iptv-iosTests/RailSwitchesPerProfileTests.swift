// RailSwitchesPerProfileTests.swift - written, not run.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct RailSwitchesPerProfileTests {
    @Test func switchesRoundTripInProfileSettings() throws {
        var settings = ProfileSettings()
        settings.showTrending = false
        settings.showGenreRails = false
        settings.hiddenGenreRails = "[\"Horror\"]"
        let data = try JSONEncoder().encode(settings)
        let back = try JSONDecoder().decode(ProfileSettings.self, from: data)
        #expect(!back.showTrending && !back.showGenreRails)
        #expect(back.showDecadeRails)
        #expect(back.hiddenGenreRails == "[\"Horror\"]")
    }
    @Test func oldProfileDecodesWithoutResettingTheRest() throws {
        let old = Data("{\"showTrending\":false,\"adultVisible\":true}".utf8)
        let settings = try JSONDecoder().decode(ProfileSettings.self, from: old)
        #expect(!settings.showTrending && settings.adultVisible)
    }
    @MainActor @Test func kidsStartWithTmdbRailsOff() {
        let settings = ProfileStoreV2.newProfileSettings(kind: .kids, preserving: nil)
        #expect(!settings.showFeatured && !settings.showTrending)
        #expect(!settings.showCuratedRails && !settings.showImportedVideos)
        #expect(!settings.adultVisible)
    }
}
