// RatingCeilingTests.swift - PRD #6 rules, pure matrices.

import Foundation
import Testing
@testable import iptv_ios

struct RatingCeilingTests {
    @Test func ceilingsByScaleAndUnratedOut() {
        #expect(RatingCeilingV2.admits(kind: "movies", certification: "G", movieCeiling: "PG", tvCeiling: ""))
        #expect(RatingCeilingV2.admits(kind: "movies", certification: "pg", movieCeiling: "PG", tvCeiling: ""))
        #expect(!RatingCeilingV2.admits(kind: "movies", certification: "PG-13", movieCeiling: "PG", tvCeiling: ""))
        #expect(!RatingCeilingV2.admits(kind: "movies", certification: "", movieCeiling: "NC-17", tvCeiling: ""))
        #expect(!RatingCeilingV2.admits(kind: "movies", certification: "NR", movieCeiling: "NC-17", tvCeiling: ""))
        #expect(!RatingCeilingV2.admits(kind: "movies", certification: "G", movieCeiling: "", tvCeiling: "TV-MA"))
        #expect(RatingCeilingV2.admits(kind: "tv", certification: "TV-Y7", movieCeiling: "", tvCeiling: "TV-G"))
        #expect(!RatingCeilingV2.admits(kind: "tv", certification: "TV-PG", movieCeiling: "R", tvCeiling: "TV-G"))
        #expect(!RatingCeilingV2.admits(kind: "tv", certification: "PG", movieCeiling: "", tvCeiling: "TV-MA"))
    }
    @Test func fenceSentence() {
        var r = KidsRestrictionV2(isKids: true, approvedFilmKeys: ["ok"],
            approvedChannelKeys: [], hiddenFilmKeys: ["hid", "show1"],
            movieCeiling: "PG", tvCeiling: "TV-G")
        // Ceiling admits, hide beats it, approval admits
        // unrated, show hide hides episodes.
        #expect(r.allowsFilm("a", showKey: "", kind: "movies", certification: "G"))
        #expect(!r.allowsFilm("hid", showKey: "", kind: "movies", certification: "G"))
        #expect(r.allowsFilm("ok", showKey: "", kind: "movies", certification: ""))
        #expect(!r.allowsFilm("ep", showKey: "show1", kind: "tv", certification: "TV-Y"))
        #expect(!r.allowsFilm("x", showKey: "", kind: "movies", certification: ""))
        #expect(!r.allowsChannel("a"))
        r.movieCeiling = ""
        #expect(!r.allowsFilm("a", showKey: "", kind: "movies", certification: "G"))
        #expect(KidsRestrictionV2().allowsFilm("hid", showKey: "", kind: "movies", certification: ""))
        #expect(r.signature.contains("h:"))
    }
    @Test func latestActionWins() {
        let h = KidsTitleStateV2.hiding("a", approved: ["a", "b"], hidden: [])
        #expect(h.approved == ["b"] && h.hidden == ["a"])
        let a = KidsTitleStateV2.approving("a", approved: h.approved, hidden: h.hidden)
        #expect(a.approved.contains("a") && a.hidden.isEmpty)
        #expect(KidsTitleStateV2.unhiding("a", hidden: ["a"]).isEmpty)
    }
    @Test func importedGroups() {
        #expect(ImportedEnablementV2.groupKey(playlistKey: "ytpl|1", videoKey: "yt|a") == "ytpl|1")
        #expect(ImportedEnablementV2.groupKey(playlistKey: "", videoKey: "yt|a") == "yt|a")
        #expect(ImportedEnablementV2.isEnabled(explicit: nil, importedByProfileId: "e", profileId: "e", isKids: false))
        #expect(!ImportedEnablementV2.isEnabled(explicit: nil, importedByProfileId: "e", profileId: "m", isKids: false))
        #expect(!ImportedEnablementV2.isEnabled(explicit: nil, importedByProfileId: "e", profileId: "k", isKids: true))
        #expect(ImportedEnablementV2.isEnabled(explicit: true, importedByProfileId: "e", profileId: "k", isKids: true))
        #expect(!ImportedEnablementV2.isEnabled(explicit: false, importedByProfileId: "e", profileId: "e", isKids: false))
        // Legacy: standard on, kids off.
        #expect(ImportedEnablementV2.isEnabled(explicit: nil, importedByProfileId: "", profileId: "m", isKids: false))
        #expect(!ImportedEnablementV2.isEnabled(explicit: nil, importedByProfileId: "", profileId: "k", isKids: true))
    }
    @Test func pinChangeAndExitOption() {
        #expect(ParentPinRecoveryV2.changeAllowed(pinSet: true, currentMatches: true, newPinValid: true))
        #expect(!ParentPinRecoveryV2.changeAllowed(pinSet: true, currentMatches: false, newPinValid: true))
        #expect(ParentPinRecoveryV2.changeAllowed(pinSet: false, currentMatches: false, newPinValid: true))
        #expect(!ParentPinRecoveryV2.changeAllowed(pinSet: false, currentMatches: false, newPinValid: false))
        #expect(ProfilePinV2.requirement(fromKind: .kids, toKind: .standard,
            targetLocked: false, parentPinSet: true, requirePinToSwitch: true) == .parent)
        #expect(ProfilePinV2.requirement(fromKind: .kids, toKind: .kids,
            targetLocked: false, parentPinSet: true, requirePinToSwitch: true) == .none)
        #expect(ProfileSettings().requirePinToSwitchProfiles == false)
        #expect(ProfileSettings().movieCeiling.isEmpty)
    }
    @Test func tmdbCertificationDecode() throws {
        let movie = #"{"id":1,"release_dates":{"results":[{"iso_3166_1":"GB","release_dates":[{"certification":"12"}]},{"iso_3166_1":"US","release_dates":[{"certification":""},{"certification":"PG"}]}]}}"#
        let d = try JSONDecoder().decode(TmdbDetailsV2.self, from: Data(movie.utf8))
        #expect(d.usCertification == "PG")
        let tv = #"{"id":2,"content_ratings":{"results":[{"iso_3166_1":"US","rating":"TV-Y7"}]}}"#
        #expect(try JSONDecoder().decode(TmdbDetailsV2.self, from: Data(tv.utf8)).usCertification == "TV-Y7")
        #expect(try JSONDecoder().decode(TmdbDetailsV2.self, from: Data(#"{"id":3}"#.utf8)).usCertification.isEmpty)
    }
    @Test func olderProfileAndSyncDecode() throws {
        let s = try JSONDecoder().decode(ProfileSettings.self, from: Data(#"{"kindRaw":"kids"}"#.utf8))
        #expect(s.kind == .kids && s.hiddenFilmKeys.isEmpty && !s.requirePinToSwitchProfiles)
        var mine = ProfileSettings()
        mine.movieCeiling = "PG"; mine.hiddenFilmKeys = ["a"]
        mine.importedGroupEnabled = ["g": true]; mine.requirePinToSwitchProfiles = true
        let round = try JSONDecoder().decode(ProfileSettings.self,
            from: JSONEncoder().encode(mine))
        #expect(round.movieCeiling == "PG" && round.hiddenFilmKeys == ["a"]
            && round.importedGroupEnabled["g"] == true && round.requirePinToSwitchProfiles)
    }
    @Test func presetsAreSugar() {
        #expect(RatingCeilingV2.presets.count == 4)
        for preset in RatingCeilingV2.presets {
            #expect(RatingCeilingV2.movieScale.contains(preset.movie))
            #expect(RatingCeilingV2.tvScale.contains(preset.tv))
        }
    }
}
