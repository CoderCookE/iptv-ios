// FreshInstallProfilesTests.swift
// Eric's fresh iPhone install (Dec 11, 2026 08:53-08:55
// EST: playlists synced in, the gate showed only Default,
// "the Eric profile does eventually show up"), as rules.
// The ordering half - sync starting in the gate instead of
// after the pick - is wiring no unit test can stand in for;
// these pin the decisions the gate and the reconcile make:
// who waits, who never waits, when the seeded Default
// retires, and every case where it must not.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite struct FreshInstallProfilesTests {
    private func facts(
        id: String = "seed", name: String = "Default",
        factory: Bool = true, activity: Bool = false,
        parent: Bool = false, seededHere: Bool = true
    ) -> LocalProfileFactsV2 {
        LocalProfileFactsV2(
            id: id, name: name, settingsAreFactoryDefaults: factory,
            hasActivity: activity, isKidsParent: parent,
            seededOnThisDevice: seededHere)
    }
    private func record(
        _ id: String, _ name: String, created: Double = 100,
        at: Double = 100, settings: String = "{}"
    ) -> SyncedProfileRecordV2 {
        SyncedProfileRecordV2(
            id: id, name: name, settingsJSON: settings,
            createdAt: created, updatedAt: at)
    }
    private var seedRecord: SyncedProfileRecordV2 {
        record("seed", "Default", created: 900, at: 900)
    }
    private var eric: SyncedProfileRecordV2 { record("eric", "Eric") }

    @Test func onlyASeedOnlyDeviceWaitsForICloud() {
        #expect(InitialProfileSyncV2.shouldWait(
            local: [facts()], cloudHasProfiles: false))
        #expect(InitialProfileSyncV2.shouldWait(
            local: [], cloudHasProfiles: false))
        // Profiles already here: reconcile, never wait.
        #expect(!InitialProfileSyncV2.shouldWait(
            local: [facts()], cloudHasProfiles: true))
        // Real local profiles, a used Default, or a second
        // card: the picker shows at once, sync folds in
        // whatever arrives later.
        #expect(!InitialProfileSyncV2.shouldWait(
            local: [facts(id: "eric", name: "Eric", factory: false)],
            cloudHasProfiles: false))
        #expect(!InitialProfileSyncV2.shouldWait(
            local: [facts(activity: true)], cloudHasProfiles: false))
        #expect(!InitialProfileSyncV2.shouldWait(
            local: [facts(), facts(id: "kid", name: "Kids", factory: false)],
            cloudHasProfiles: false))
    }

    @Test func untouchedSeedRetiresAndSyncedProfilesLead() {
        let retire = SeededDefaultV2.shouldRetire(
            facts(), localContentHash: seedRecord.contentHash,
            remote: [eric], tombstones: [:])
        #expect(retire)
        // What the reconcile then merges: the seed
        // tombstoned at sync time, however fresh its own
        // stamp - a just-seeded Default never outranks or
        // outlives the household's profiles.
        let merged = SyncMergeV2.mergeProfiles(
            local: [seedRecord],
            remote: [eric, record("kid", "Kids", created: 200, at: 200)],
            tombstones: ["seed": 900])
        #expect(merged.records.map(\.name) == ["Eric", "Kids"])
        #expect(merged.deleted == ["seed"])
    }

    @Test func lateArrivingProfilesFindTheSeedUnpushedThenRetireIt() {
        // First reconcile, KVS silent: the seed stands
        // locally and its write is withheld, so the
        // Default-only dictionary can never conflict with
        // the download still on its way.
        #expect(InitialProfileSyncV2.withholdsSeedOnlyWrite(
            local: [facts()], cloudHasProfiles: false))
        let first = SyncMergeV2.mergeProfiles(
            local: [seedRecord], remote: [], tombstones: [:])
        #expect(first.records.map(\.name) == ["Default"])
        // didChangeExternally, minutes later: same rules as
        // profiles that were here at the gate.
        #expect(!InitialProfileSyncV2.withholdsSeedOnlyWrite(
            local: [facts()], cloudHasProfiles: true))
        let retire = SeededDefaultV2.shouldRetire(
            facts(), localContentHash: seedRecord.contentHash,
            remote: [eric], tombstones: [:])
        #expect(retire)
        let late = SyncMergeV2.mergeProfiles(
            local: [seedRecord], remote: [eric],
            tombstones: ["seed": 1_200])
        #expect(late.records.map(\.name) == ["Eric"])
    }

    @Test func aUsedDefaultIsKeptWholeBesideSyncedProfiles() {
        // Entered and starred something, a toggle saved
        // into it, renamed, or named a kid's parent: each
        // one alone keeps it, duplicate-looking or not.
        let used = [
            facts(activity: true),
            facts(factory: false),
            facts(name: "Living room"),
            facts(parent: true),
        ]
        for fact in used {
            let retire = SeededDefaultV2.shouldRetire(
                fact, localContentHash: seedRecord.contentHash,
                remote: [eric], tombstones: [:])
            #expect(!retire)
        }
        // And a used seed syncs normally even while the
        // cloud side is empty - it is a real profile now.
        #expect(!InitialProfileSyncV2.withholdsSeedOnlyWrite(
            local: [facts(activity: true)], cloudHasProfiles: false))
    }

    @Test func theSeedStandsWhenNothingSyncedSurvives() {
        // No cloud profiles, or every one tombstoned: never
        // zero profiles.
        #expect(!SeededDefaultV2.shouldRetire(
            facts(), localContentHash: seedRecord.contentHash,
            remote: [], tombstones: [:]))
        #expect(!SeededDefaultV2.shouldRetire(
            facts(), localContentHash: seedRecord.contentHash,
            remote: [eric], tombstones: ["eric": 500]))
    }

    @Test func aDefaultTheHouseholdKnowsIsNotOursToRetire() {
        // In iCloud, but this device did not seed it (it
        // traveled before the marker existed, or it is a
        // profile someone means to have): kept.
        #expect(!SeededDefaultV2.shouldRetire(
            facts(seededHere: false),
            localContentHash: seedRecord.contentHash,
            remote: [eric, seedRecord], tombstones: [:]))
        // Seeded here and the cloud copy is the untouched
        // row itself: retires, tombstone and all.
        #expect(SeededDefaultV2.shouldRetire(
            facts(), localContentHash: seedRecord.contentHash,
            remote: [eric, seedRecord], tombstones: [:]))
        // Seeded here, but another device edited it: the
        // edit is somebody using it. Kept.
        let edited = record(
            "seed", "Default", created: 900, at: 950,
            settings: "{\"onlyGuideData\":true}")
        #expect(!SeededDefaultV2.shouldRetire(
            facts(), localContentHash: seedRecord.contentHash,
            remote: [eric, edited], tombstones: [:]))
    }
}

/// The provenance marker ensureDefaultProfile writes, on
/// the real store. Serialized and main-actor like
/// ProfileStoreV2Tests: the marker and the active id live
/// in shared UserDefaults, and each test restores what it
/// found.
@Suite(.serialized)
@MainActor
struct SeededDefaultMarkerTests {
    @Test func seedingRecordsProvenanceAndASecondEnsureKeepsIt() throws {
        let savedActive = ProfileStoreV2.activeProfileId
        let savedSeed = ProfileStoreV2.seededDefaultProfileId
        defer {
            ProfileStoreV2.activeProfileId = savedActive
            ProfileStoreV2.seededDefaultProfileId = savedSeed
        }
        ProfileStoreV2.activeProfileId = nil
        ProfileStoreV2.seededDefaultProfileId = nil
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)

        ProfileStoreV2.ensureDefaultProfile(context: context)
        let profiles = try context.fetch(FetchDescriptor<ViewingProfileV2>())
        #expect(profiles.count == 1)
        #expect(ProfileStoreV2.seededDefaultProfileId == profiles.first?.id)

        ProfileStoreV2.ensureDefaultProfile(context: context)
        let again = try context.fetch(FetchDescriptor<ViewingProfileV2>())
        #expect(again.count == 1)
        #expect(ProfileStoreV2.seededDefaultProfileId == profiles.first?.id)
    }
}
