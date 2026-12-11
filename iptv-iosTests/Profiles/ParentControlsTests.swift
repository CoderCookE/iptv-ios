// ParentControlsTests.swift
//
// Dec 11, 2026, Eric: "the parents control on the kid
// profile are a bit lax, we need to require a parent pin
// for the kids profile, the settings need to be behind
// that pin, and we want to make sure that turning on a
// new profile doesn't automatically turn It on for
// everyone" - clarified: "add anew source yea sorry".
// The pure doors, the one enablement rule, and approval
// switching a source on for the kid it was approved for.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct ParentControlsTests {

    // MARK: - Who a source is on for

    @Test func newSourceIsItsAddersAlone() {
        // The bug, exactly: no map entry used to read the
        // row, and every add inserts the row switched on.
        #expect(SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: true,
            addedByProfileId: "eric", profileId: "eric"))
        #expect(!SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: true,
            addedByProfileId: "eric", profileId: "meghan"))
        #expect(!SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: true,
            addedByProfileId: "eric", profileId: "kid"))
        // An import can land a source switched off; the
        // adder does not override the file.
        #expect(!SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: false,
            addedByProfileId: "eric", profileId: "eric"))
    }

    @Test func explicitSwitchAndLegacyRowsKeepTheirMeaning() {
        // An explicit switch always wins, both ways.
        #expect(SourceEnablementV2.isEnabled(
            explicit: true, rowEnabled: true,
            addedByProfileId: "eric", profileId: "kid"))
        #expect(!SourceEnablementV2.isEnabled(
            explicit: false, rowEnabled: true,
            addedByProfileId: "eric", profileId: "eric"))
        // Legacy rows (no adder) read the row, so nothing
        // a household already watches turns off.
        #expect(SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: true,
            addedByProfileId: "", profileId: "kid"))
        #expect(!SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: false,
            addedByProfileId: "", profileId: "eric"))
        // No profile yet reads the row.
        #expect(SourceEnablementV2.isEnabled(
            explicit: nil, rowEnabled: true,
            addedByProfileId: "eric", profileId: nil))
    }

    @Test func rowsReadThroughTheOneRule() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let eric = ViewingProfileV2(id: "eric", name: "Eric")
        let kid = ViewingProfileV2(id: "kid", name: "Sam")
        var kidSettings = ProfileSettings()
        kidSettings.kind = .kids
        kidSettings.parentProfileId = "eric"
        context.insert(eric)
        context.insert(kid)
        kid.settings = kidSettings
        let playlist = PlaylistV2(
            slug: "new-panel", name: "New",
            url: "https://example.com/new.m3u", kind: .both)
        playlist.addedByProfileId = "eric"
        context.insert(playlist)
        let archive = OnDemandSourceV2(
            id: "new-archive", type: .archive_collection, name: "Archive")
        archive.addedByProfileId = "eric"
        context.insert(archive)
        try context.save()

        #expect(ProfileStoreV2.isPlaylistEnabled(playlist, profile: eric))
        #expect(!ProfileStoreV2.isPlaylistEnabled(playlist, profile: kid))
        #expect(GuideProfileSelection.isPlaylistEnabled(playlist, profile: eric))
        #expect(!GuideProfileSelection.isPlaylistEnabled(playlist, profile: kid))
        #expect(ProfileStoreV2.isSourceEnabled(archive, profile: eric))
        #expect(!ProfileStoreV2.isSourceEnabled(archive, profile: kid))
        // The parent can still find it to approve from:
        // scope is the kid's sources and the parent's.
        #expect(KidsApprovalV2.sourceInApprovalScope(
            playlist, kid: kid, profiles: [eric, kid]))
        #expect(KidsApprovalV2.sourceInApprovalScope(
            archive, kid: kid, profiles: [eric, kid]))
    }

    @Test func approvingSwitchesTheSourceOnForThatKidOnly() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let kid = ViewingProfileV2(id: "kid", name: "Sam")
        let sibling = ViewingProfileV2(id: "sibling", name: "Jo")
        for profile in [kid, sibling] {
            var settings = ProfileSettings()
            settings.kind = .kids
            context.insert(profile)
            profile.settings = settings
        }
        context.insert(FilmSourceV2(
            filmKey: "film-1", url: "https://example.com/f.mp4",
            format: "mp4", sourceSlug: "new-panel", rank: 0))
        try context.save()

        KidsApprovalV2.toggle(
            key: "new-panel|chan-1", isFilm: false,
            profile: kid, context: context)
        #expect(kid.settings.sourceEnabled["new-panel"] == true)
        #expect(sibling.settings.sourceEnabled["new-panel"] == nil)

        // Removal changes no switch: other approvals may
        // live in that source.
        KidsApprovalV2.toggle(
            key: "new-panel|chan-1", isFilm: false,
            profile: kid, context: context)
        #expect(kid.settings.approvedChannelKeys.isEmpty)
        #expect(kid.settings.sourceEnabled["new-panel"] == true)

        // A film key carries no slug; its sources do.
        var fresh = kid.settings
        fresh.sourceEnabled = [:]
        kid.settings = fresh
        KidsApprovalV2.toggle(
            key: "film-1", isFilm: true, profile: kid, context: context)
        #expect(kid.settings.sourceEnabled["new-panel"] == true)
    }

    @Test func newStandardProfileCopiesEffectiveSwitches() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let eric = ViewingProfileV2(id: "eric", name: "Eric")
        context.insert(eric)
        let mine = PlaylistV2(
            slug: "mine", name: "Mine",
            url: "https://example.com/a.m3u", kind: .live)
        mine.addedByProfileId = "eric"
        let theirs = PlaylistV2(
            slug: "theirs", name: "Theirs",
            url: "https://example.com/b.m3u", kind: .live)
        theirs.addedByProfileId = "meghan"
        context.insert(mine)
        context.insert(theirs)
        try context.save()

        let copied = ProfileStoreV2.copyingSourceSwitches(
            ProfileSettings(), from: eric, context: context)
        #expect(copied.sourceEnabled["mine"] == true)
        #expect(copied.sourceEnabled["theirs"] == false)
    }

    @Test func syncedSourceCarriesItsAdderAndOlderDocumentsDecode() throws {
        let item = SyncedPlaylistV2(
            syncId: "https://example.com/new.m3u", updatedAt: Date(),
            slug: "new-panel", name: "New",
            url: "https://example.com/new.m3u", kindRaw: "live",
            isEnabled: true, country: "", category: "", epgURL: "",
            epgLabel: "", authKindRaw: "none", authUsername: "",
            vpnOnly: false, refererOverride: "", userAgentOverride: "",
            createdAt: Date(), addedByProfileId: "eric")
        let data = try JSONEncoder().encode(item)
        let back = try JSONDecoder().decode(SyncedPlaylistV2.self, from: data)
        #expect(back.addedByProfileId == "eric")

        // A document written before the field existed.
        var object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "addedByProfileId")
        let older = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(
            SyncedPlaylistV2.self, from: older)
        #expect(decoded.addedByProfileId == nil)
    }

    // MARK: - The doors

    @Test func settingsInKidsIsBehindThePinWhole() {
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .kids, hasKids: true,
            parentPinSet: true, unlocked: false) == .needsPin)
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .kids, hasKids: true,
            parentPinSet: true, unlocked: true) == .open)
        // No PIN yet: locked, never setup - the person
        // holding a kids session may be the kid.
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .kids, hasKids: true,
            parentPinSet: false, unlocked: false) == .lockedNoPin)
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .kids, hasKids: true,
            parentPinSet: false, unlocked: true) == .lockedNoPin)
    }

    @Test func legacyHouseholdClosesAtTheFirstAdultDoor() {
        // Standard profile, kids exist, no PIN: set one
        // before Settings opens.
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .standard, hasKids: true,
            parentPinSet: false, unlocked: false) == .needsSetup)
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .standard, hasKids: true,
            parentPinSet: true, unlocked: false) == .open)
        #expect(ParentControlsV2.settingsDoor(
            activeKind: .standard, hasKids: false,
            parentPinSet: false, unlocked: false) == .open)
        #expect(ParentControlsV2.adultEntryNeedsPinSetup(
            targetKind: .standard, hasKids: true, parentPinSet: false))
        // A kid is never locked out of approved content
        // while the household waits for an adult.
        #expect(!ParentControlsV2.adultEntryNeedsPinSetup(
            targetKind: .kids, hasKids: true, parentPinSet: false))
        #expect(!ParentControlsV2.adultEntryNeedsPinSetup(
            targetKind: .standard, hasKids: true, parentPinSet: true))
        #expect(!ParentControlsV2.adultEntryNeedsPinSetup(
            targetKind: .standard, hasKids: false, parentPinSet: false))
    }

    @Test func approvalDoorNeverOffersSetupToAKidsSession() {
        // The old hole: no PIN, kids session, and the pad
        // offered to create the parent PIN.
        #expect(ParentControlsV2.approvalDoor(
            activeKind: .kids, parentPinSet: false) == .lockedNoPin)
        #expect(ParentControlsV2.approvalDoor(
            activeKind: .kids, parentPinSet: true) == .needsPin)
        #expect(ParentControlsV2.approvalDoor(
            activeKind: .standard, parentPinSet: false) == .needsSetup)
        #expect(ParentControlsV2.approvalDoor(
            activeKind: .standard, parentPinSet: true) == .needsPin)
    }

    @Test func aKidCannotBeCreatedWithoutAParentPin() {
        #expect(ParentControlsV2.kidCreationAllowed(
            parentPinSet: true, offeredPin: ""))
        #expect(ParentControlsV2.kidCreationAllowed(
            parentPinSet: false, offeredPin: "1234"))
        #expect(!ParentControlsV2.kidCreationAllowed(
            parentPinSet: false, offeredPin: ""))
        #expect(!ParentControlsV2.kidCreationAllowed(
            parentPinSet: false, offeredPin: "123"))
        #expect(!ParentControlsV2.kidCreationAllowed(
            parentPinSet: false, offeredPin: "12ab"))
        // The throttle every door shares.
        #expect(ProfilePinV2.pauseSeconds(wrongAttempts: 2) == 0)
        #expect(ProfilePinV2.pauseSeconds(wrongAttempts: 3) == 30)
    }
}
