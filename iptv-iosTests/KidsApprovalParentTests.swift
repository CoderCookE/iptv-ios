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

/// The 21:44 loading-screen hang: the budget must land
/// even when the work never finishes. The fake is
/// cancellable and cancelled - no leaked never-ending
/// task (the AppPreloadV2Tests lesson).
@Suite(.serialized)
@MainActor
struct PreloadHardBudgetTests {

    @Test func neverFinishingWorkCannotExtendTheBudget() async {
        let completion = PreloadCompletionV2()
        let work = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if !Task.isCancelled { completion.isDone = true }
        }
        let started = Date()
        await PreloadBudgetV2.landWithin(seconds: 0.3, completion: completion)
        let elapsed = Date().timeIntervalSince(started)
        work.cancel()
        #expect(elapsed < 2.0)
        #expect(!completion.isDone)
    }

    @Test func fastWorkLandsAtOnce() async {
        let completion = PreloadCompletionV2()
        completion.isDone = true
        let started = Date()
        await PreloadBudgetV2.landWithin(seconds: 8, completion: completion)
        #expect(Date().timeIntervalSince(started) < 1.0)
    }
}
