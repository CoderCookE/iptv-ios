// KidsApprovalParentTests.swift
//
// Dec 10, 2026 21:32-21:37: approval Eric could not
// find, each kid their own list, approve for all your
// kids, one parent per kid picked first. Written, not
// run - no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct KidsApprovalParentTests {

    private func standard(_ name: String, at seconds: TimeInterval) -> ViewingProfileV2 {
        let profile = ViewingProfileV2(
            name: name, createdAt: Date(timeIntervalSince1970: seconds))
        profile.settings = ProfileSettings()
        return profile
    }

    private func kid(
        _ name: String, parent: ViewingProfileV2?, at seconds: TimeInterval = 100
    ) -> ViewingProfileV2 {
        let profile = ViewingProfileV2(
            name: name, createdAt: Date(timeIntervalSince1970: seconds))
        var settings = ProfileSettings()
        settings.kind = .kids
        settings.parentProfileId = parent?.id ?? ""
        profile.settings = settings
        return profile
    }

    @Test func actionsNameTheKidAndAllKidsNeedsTwo() {
        #expect(KidsApprovalLogicV2.actionTitle(name: "Sam", approved: false)
                == "Approve for Sam")
        #expect(KidsApprovalLogicV2.actionTitle(name: "Sam", approved: true)
                .contains("Sam"))
        #expect(!KidsApprovalLogicV2.showsAllKids(kidsCount: 1))
        #expect(KidsApprovalLogicV2.showsAllKids(kidsCount: 2))
        #expect(KidsApprovalLogicV2.emptyMessage(name: "Sam").contains("parent PIN"))
        #expect(KidsApprovalLogicV2.emptyMessage(name: "Sam").contains("own list"))
        #expect(!KidsApprovalLogicV2.showsDetailApproval(activeIsKids: true, kidsCount: 2))
        #expect(KidsApprovalLogicV2.showsDetailApproval(activeIsKids: false, kidsCount: 1))
    }

    @Test func listsArePerKidAndAllKidsWritesEachOwn() {
        // The pure writes the all-kids action applies to
        // each list separately: removing one kid later
        // cannot touch the other.
        var sam = KidsApprovalLogicV2.setting([], key: "c1", approved: true)
        var jo = KidsApprovalLogicV2.setting(["c9"], key: "c1", approved: true)
        #expect(sam == ["c1"] && jo == ["c9", "c1"])
        sam = KidsApprovalLogicV2.toggled(sam, key: "c1")
        #expect(sam.isEmpty && jo.contains("c1"))
        jo = KidsApprovalLogicV2.setting(jo, key: "c1", approved: false)
        #expect(jo == ["c9"])
        #expect(KidsApprovalLogicV2.merged(["a"], adding: ["a", "b"]) == ["a", "b"])
    }

    @Test func kidsEnforcementUnchangedByParentMode() {
        var restriction = KidsRestrictionV2()
        restriction.isKids = true
        restriction.approvedFilmKeys = ["ep1"]
        restriction.approvedChannelKeys = ["c1"]
        #expect(restriction.allowsFilm("ep1", showKey: "show"))
        #expect(!restriction.allowsFilm("ep2", showKey: "show"))
        #expect(restriction.allowsChannel("c1"))
        #expect(!restriction.allowsChannel("c2"))
    }

    @Test func parentRulesLegacyRightsAndDeletion() {
        let dad = standard("Dad", at: 1)
        let mum = standard("Mum", at: 2)
        let sam = kid("Sam", parent: dad)
        let legacy = kid("Jo", parent: nil, at: 101)
        let profiles = [mum, sam, legacy, dad]
        #expect(KidsParentV2.parent(of: sam, in: profiles)?.id == dad.id)
        // Legacy: oldest standard, and said out loud.
        #expect(KidsParentV2.parent(of: legacy, in: profiles)?.id == dad.id)
        #expect(KidsParentV2.isLegacyAssignment(legacy, in: profiles))
        #expect(KidsParentV2.relationshipLine(kid: legacy, in: profiles)
                .contains("assigned automatically"))
        #expect(KidsParentV2.canManage(active: dad, kid: sam, in: profiles))
        #expect(!KidsParentV2.canManage(active: mum, kid: sam, in: profiles))
        #expect(!KidsParentV2.canManage(active: sam, kid: sam, in: profiles))
        #expect(KidsParentV2.kids(of: dad, in: profiles).count == 2)
        #expect(KidsParentV2.deletionBlocker(dad, in: profiles) != nil)
        #expect(KidsParentV2.deletionBlocker(mum, in: profiles) == nil)
    }

    @Test func kidStartsFromParentAndRelationshipSyncsInSettings() throws {
        let dad = standard("Dad", at: 1)
        var dadSettings = dad.settings
        dadSettings.sourceEnabled = ["panel": true, "other": false]
        dadSettings.adultVisible = true
        dadSettings.approvedFilmKeys = ["never-copied"]
        dad.settings = dadSettings
        let settings = KidsParentV2.kidsSettings(parent: dad)
        #expect(settings.kind == .kids)
        #expect(settings.parentProfileId == dad.id)
        #expect(settings.sourceEnabled == dadSettings.sourceEnabled)
        #expect(!settings.adultVisible)
        #expect(settings.approvedFilmKeys.isEmpty)
        #expect(settings.accessPinRecord.isEmpty)
        // The synced payload is the settings JSON whole, so
        // the relationship and the kid's own list travel
        // with the kid's profile row.
        var withList = settings
        withList.approvedChannelKeys = ["c1"]
        let data = try JSONEncoder().encode(withList)
        let decoded = try JSONDecoder().decode(ProfileSettings.self, from: data)
        #expect(decoded.parentProfileId == dad.id)
        #expect(decoded.approvedChannelKeys == ["c1"])
        // An older payload without the field decodes whole.
        let old = try JSONDecoder().decode(
            ProfileSettings.self, from: Data(#"{"kindRaw":"kids"}"#.utf8))
        #expect(old.kind == .kids && old.parentProfileId.isEmpty)
    }

    @Test func creationRequiresChosenParentAndSuggestedPinIsOptional() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let dad = standard("Dad", at: 1)
        context.insert(dad)
        let sam = KidsParentV2.createKid(
            name: "Sam", parent: dad, kidPin: "",
            suggestedParentPin: "", context: context)
        #expect(sam.settings.parentProfileId == dad.id)
        #expect(!dad.settings.isPinLocked)   // skipped, never blocking
        let jo = KidsParentV2.createKid(
            name: "Jo", parent: dad, kidPin: "",
            suggestedParentPin: "1234", context: context)
        #expect(jo.settings.parentProfileId == dad.id)
        #expect(dad.settings.isPinLocked)    // suggested PIN applied
        // A parent with kids cannot be deleted, backstop
        // included; reassigning frees them.
        let profiles = [dad, sam, jo]
        #expect(!ProfileStoreV2.deleteProfile(dad, profiles: profiles, context: context))
        let mum = standard("Mum", at: 2)
        context.insert(mum)
        for child in [sam, jo] {
            var settings = child.settings
            settings.parentProfileId = mum.id
            child.settings = settings
        }
        #expect(KidsParentV2.deletionBlocker(dad, in: [dad, mum, sam, jo]) == nil)
    }

    @Test func approvedListAddRemoveThroughTheStore() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let dad = standard("Dad", at: 1)
        context.insert(dad)
        let sam = KidsParentV2.createKid(
            name: "Sam", parent: dad, kidPin: "",
            suggestedParentPin: "", context: context)
        let jo = KidsParentV2.createKid(
            name: "Jo", parent: dad, kidPin: "",
            suggestedParentPin: "", context: context)
        KidsApprovalV2.setForAllKids(
            key: "film1", isFilm: true, approved: true,
            profiles: [sam, jo], context: context)
        #expect(sam.settings.approvedFilmKeys == ["film1"])
        #expect(jo.settings.approvedFilmKeys == ["film1"])
        KidsApprovalV2.toggle(
            key: "film1", isFilm: true, profile: sam, context: context)
        #expect(sam.settings.approvedFilmKeys.isEmpty)
        #expect(jo.settings.approvedFilmKeys == ["film1"])
        KidsApprovalV2.copyList(from: jo, to: sam, context: context)
        #expect(sam.settings.approvedFilmKeys == ["film1"])
    }
}

/// A deterministic clock for the budget tests (Dec 11,
/// 2026): sleep advances fake time by exactly the slice
/// and counts it, and onSleep lets a test finish the
/// work or press Start now at an exact slice. No wall
/// clock anywhere - CI's scheduler starved a 0.3s budget
/// to 17.18s and 14.38s, and raising allowances was
/// measuring the runner, not the budget.
@MainActor
final class FakePreloadClock {
    private(set) var current = Date(timeIntervalSince1970: 1_796_000_000)
    private(set) var slices = 0
    var onSleep: ((Int) -> Void)?
    var clock: PreloadWaitClockV2 {
        PreloadWaitClockV2(
            now: { self.current },
            sleep: { seconds in
                self.slices += 1
                self.current = self.current.addingTimeInterval(seconds)
                self.onSleep?(self.slices)
            })
    }
}

/// The 21:44 loading-screen hang: the budget must land
/// even when the work never finishes - proved on the
/// fake clock by exact slices, never elapsed time.
@Suite(.serialized)
@MainActor
struct PreloadHardBudgetTests {

    @Test func neverFinishingWorkCannotExtendTheBudget() async {
        let completion = PreloadCompletionV2()
        let fake = FakePreloadClock()
        // The work would finish at 60 fake seconds (600
        // slices): a wait that awaited it, or ignored the
        // cap, returns at 600 slices with isDone true and
        // fails every expectation below - no hang, no
        // scheduler in the verdict.
        fake.onSleep = { slices in
            if slices >= 600 { completion.isDone = true }
        }
        await PreloadBudgetV2.landWithin(
            seconds: 0.3, completion: completion, clock: fake.clock)
        // Held the whole budget (3 x 100ms, not an early
        // return), ended by the cap, work still unfinished.
        #expect(fake.slices == 3)
        #expect(!completion.isDone)
    }

    @Test func fastWorkLandsAtOnce() async {
        let completion = PreloadCompletionV2()
        completion.isDone = true
        let fake = FakePreloadClock()
        await PreloadBudgetV2.landWithin(
            seconds: 30, completion: completion, clock: fake.clock)
        // Finished work is held for zero slices; a wait
        // that ignored isDone would take 300.
        #expect(fake.slices == 0)
    }

    @Test func workFinishingMidWaitEndsItThere() async {
        let completion = PreloadCompletionV2()
        let fake = FakePreloadClock()
        fake.onSleep = { slices in
            if slices == 5 { completion.isDone = true }
        }
        await PreloadBudgetV2.landWithin(
            seconds: 30, completion: completion, clock: fake.clock)
        #expect(fake.slices == 5)
    }
}

/// Hold a channel, add it to a kid (Eric, Dec 11, 2026
/// 01:01 EST: "pressing and holding a channel is
/// supposed to also have the option of adding it to a
/// kids profile I thought?"). The TV Guide row had it,
/// unguarded; TV search, the iPhone Guide rows and
/// iPhone search did not. One builder now, adult blocked
/// in menu and logic. Written, not run - no Xcode here.
@Suite(.serialized)
@MainActor
struct ChannelKidsMenuTests {

    private func kid(_ name: String, approved: [String] = []) -> ViewingProfileV2 {
        let profile = ViewingProfileV2(
            name: name, createdAt: Date(timeIntervalSince1970: 100))
        var settings = ProfileSettings()
        settings.kind = .kids
        settings.approvedChannelKeys = approved
        profile.settings = settings
        return profile
    }

    @Test func adultAndCompoundAdultAreBlockedByTheChannelsOwnCategories() {
        #expect(KidsApprovalLogicV2.channelIsAdult(
            categoryKeys: ";XXX Adult;"))
        // Compound: held in Sports, also sits in an adult
        // category - still adult, the Share scan's rule.
        #expect(KidsApprovalLogicV2.channelIsAdult(
            categoryKeys: ";Sports;Adult 18+;"))
        #expect(!KidsApprovalLogicV2.channelIsAdult(
            categoryKeys: ";Sports;Kids;"))
        #expect(!KidsApprovalLogicV2.channelIsAdult(categoryKeys: ""))
        // Adult Swim stays a cartoon block.
        #expect(!KidsApprovalLogicV2.channelIsAdult(
            categoryKeys: ";Adult Swim;"))
    }

    @Test func menuAbsenceKidsProfileNoKidsAndAdult() {
        let clean = ";Sports;"
        #expect(!KidsApprovalLogicV2.showsChannelKidsMenu(
            activeIsKids: true, kidsCount: 2,
            categoryKeys: clean, anyApproved: false))
        #expect(!KidsApprovalLogicV2.showsChannelKidsMenu(
            activeIsKids: false, kidsCount: 0,
            categoryKeys: clean, anyApproved: false))
        #expect(KidsApprovalLogicV2.showsChannelKidsMenu(
            activeIsKids: false, kidsCount: 1,
            categoryKeys: clean, anyApproved: false))
        // Adult: no Add, so no menu - unless a kid already
        // has it, when removal must stay reachable.
        #expect(!KidsApprovalLogicV2.showsChannelKidsMenu(
            activeIsKids: false, kidsCount: 2,
            categoryKeys: ";Sports;XXX Adult;", anyApproved: false))
        #expect(KidsApprovalLogicV2.showsChannelKidsMenu(
            activeIsKids: false, kidsCount: 2,
            categoryKeys: ";Sports;XXX Adult;", anyApproved: true))
        #expect(!KidsApprovalLogicV2.channelKidsItemShown(
            categoryKeys: ";XXX Adult;", approved: false))
        #expect(KidsApprovalLogicV2.channelKidsItemShown(
            categoryKeys: ";XXX Adult;", approved: true))
    }

    @Test func writesRefuseAdultAllowRemovalAndIsolateKids() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let sam = kid("Sam")
        let jo = kid("Jo", approved: ["adult1"])
        context.insert(sam); context.insert(jo)

        // The logic refuses, not only the menu.
        #expect(!KidsApprovalV2.toggleChannel(
            key: "adult1", categoryKeys: ";Sports;XXX Adult;",
            profile: sam, context: context))
        #expect(sam.settings.approvedChannelKeys.isEmpty)
        #expect(!KidsApprovalV2.setChannelForAllKids(
            key: "adult2", categoryKeys: ";XXX Adult;", approved: true,
            profiles: [sam, jo], context: context))
        #expect(!jo.settings.approvedChannelKeys.contains("adult2"))

        // An approval from before the block removes fine,
        // and touches only that kid.
        #expect(KidsApprovalV2.toggleChannel(
            key: "adult1", categoryKeys: ";Sports;XXX Adult;",
            profile: jo, context: context))
        #expect(jo.settings.approvedChannelKeys.isEmpty)

        // Clean channel: add, state, remove - per kid.
        #expect(KidsApprovalV2.toggleChannel(
            key: "c1", categoryKeys: ";Sports;",
            profile: sam, context: context))
        #expect(sam.settings.approvedChannelKeys == ["c1"])
        #expect(jo.settings.approvedChannelKeys.isEmpty)
        #expect(KidsApprovalLogicV2.actionTitle(name: "Sam", approved: true)
                .contains("remove"))
    }

    @Test func allKidsAddsOnlyWhereMissing() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let sam = kid("Sam", approved: ["c1", "keep"])
        let jo = kid("Jo")
        context.insert(sam); context.insert(jo)
        #expect(KidsApprovalV2.setChannelForAllKids(
            key: "c1", categoryKeys: ";Sports;", approved: true,
            profiles: [sam, jo], context: context))
        // No duplicate where it already was, nothing else lost.
        #expect(sam.settings.approvedChannelKeys == ["c1", "keep"])
        #expect(jo.settings.approvedChannelKeys == ["c1"])
        #expect(KidsApprovalLogicV2.allKidsTitle(approvedForAll: true)
                .contains("remove from all"))
        #expect(KidsApprovalV2.setChannelForAllKids(
            key: "c1", categoryKeys: ";Sports;", approved: false,
            profiles: [sam, jo], context: context))
        #expect(sam.settings.approvedChannelKeys == ["keep"])
        #expect(jo.settings.approvedChannelKeys.isEmpty)
    }

    @Test func menuKidsIsNobodyInsideKids() {
        let sam = kid("Sam")
        #expect(KidsApprovalV2.menuKids(
            profiles: [sam], activeIsKids: true).isEmpty)
    }
}
