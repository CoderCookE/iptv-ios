// SetupPurgeGuardV2.swift
//
// The purge guard (Eric, Dec 19, 2026: "After a few
// days the Apple TV removed all my playlists... we
// probably need an extra guard on the Apple TV in case
// Apple purges data").
//
// What happened, in the shape this file defends
// against: tvOS keeps an app's local data in storage
// the system may purge while the app is away. The TV
// came back to an empty store, seeded a fresh Default
// profile and the demo samples, and its setup sync then
// treated that emptiness as truth — the household's
// playlists vanished, and the emptied state could
// travel to the phone. The merge in SetupSyncV2 already
// knew absence is not deletion; what it could not tell
// was "this store was just recreated" from "the user
// deleted things here", and "iCloud has not delivered
// the document yet" from "there is no document". This
// file is those distinctions, as pure decisions the
// tests can pin:
//
// - A durable marker (Keychain, device-local: counts
//   and a hash, never a name or an address) remembers
//   that THIS device had a setup, and which store file
//   it had it in. Keychain items live outside the app
//   container the system purges, so the marker is
//   expected to survive a purge — best-effort, not a
//   promise: if it is gone too, the rules below still
//   degrade safely.
// - A store recreated since the marker was written
//   cannot generate tombstones. Its rows did not get
//   deleted; they were taken.
// - A device that has synced before and cannot read
//   the cloud document right now (not downloaded yet,
//   or undecodable) is sync-read-only: it applies
//   nothing destructive and writes nothing back. An
//   unread document is unknown, never "empty".
// - A seed-only device (nothing but the demo samples)
//   publishes nothing before its first download — the
//   setup-document twin of the profile gate's rule.
// - If the marker remembers playlists and BOTH the
//   local store and the cloud document say none, that
//   is not a fresh install to celebrate with samples:
//   it is a mismatch. The engine stays read-only and
//   the alarm line below is what Settings shows, until
//   the user adds a source or another device restores
//   the document.
//
// The engine (SetupSyncEngineV2) gathers the facts;
// every decision lives here.

import Foundation

nonisolated enum SetupPurgeGuardV2 {

    /// What this device last knew of its own setup.
    /// Counts and a document hash only — no profile
    /// names, no addresses, nothing worth stealing and
    /// nothing that identifies content.
    struct Marker: Codable, Equatable, Sendable {
        var playlistCount: Int
        var sourceCount: Int
        var profileCount: Int
        /// Creation date of the store file those counts
        /// were true in. A different store file now
        /// means this store was recreated since.
        var storeCreatedAt: Date?
        var docHash: String
        var updatedAt: Date
    }

    struct Assessment: Equatable, Sendable {
        /// May publish the merged document to iCloud.
        var mayWrite: Bool
        /// May this sync turn missing rows into
        /// tombstones at all (the mass-disappearance
        /// rule inside stamp applies on top of this).
        var mayTombstone: Bool
        var storeRecreated: Bool
        var seedOnly: Bool
        /// Set when marker and reality disagree beyond
        /// repair by sync: the recovery notice.
        var mismatchAlarm: String?
    }

    /// Sample rows are the seed, not a setup: every
    /// sample playlist slug and On Demand source id
    /// carries the prefix.
    static func isSampleSlug(_ slug: String) -> Bool {
        slug.hasPrefix("sample-")
    }

    /// A different store file than the one the marker
    /// was written against means recreation. Missing
    /// dates prove nothing either way.
    static func storeRecreated(
        markerStoreCreatedAt: Date?, currentStoreCreatedAt: Date?
    ) -> Bool {
        guard let marked = markerStoreCreatedAt,
              let current = currentStoreCreatedAt else { return false }
        return marked != current
    }

    static func assess(
        localUserPlaylists: Int, localPlaylists: Int,
        localUserSources: Int, localSources: Int,
        cloudKnown: Bool, cloudPlaylists: Int,
        hasPreviousSnapshot: Bool, marker: Marker?,
        storeRecreated: Bool, now: Date
    ) -> Assessment {
        let hasSyncedBefore = hasPreviousSnapshot || marker != nil
        let seedOnly = localUserPlaylists == 0 && localUserSources == 0
            && (localPlaylists > 0 || localSources > 0)

        var alarm: String? = nil
        if let marker, marker.playlistCount > 0,
           localUserPlaylists == 0, cloudKnown, cloudPlaylists == 0 {
            let when = marker.updatedAt
                .formatted(date: .abbreviated, time: .omitted)
            alarm = "This device had \(marker.playlistCount) playlist"
                + (marker.playlistCount == 1 ? "" : "s")
                + " on \(when); they are missing from this device and "
                + "from iCloud sync. Setup sync is paused on this "
                + "device until you add a source here or restore on "
                + "another device."
        }

        var mayWrite = true
        if !cloudKnown && hasSyncedBefore {
            // The document exists (we have written one
            // before) but cannot be read right now:
            // unknown is not empty, and writing would
            // replace the household's setup with this
            // device's possibly-fresh local state.
            mayWrite = false
        } else if !cloudKnown && seedOnly {
            // Nothing here but the seed and no document
            // read yet: publishing now could beat the
            // first download of a household document
            // that already exists (the profiles rule,
            // InitialProfileSyncV2.withholdsSeedOnlyWrite,
            // for the setup document).
            mayWrite = false
        }
        if alarm != nil {
            // The tripwire: freeze this device's setup
            // sync rather than let it ratify the loss.
            mayWrite = false
        }

        var mayTombstone = true
        if storeRecreated {
            mayTombstone = false
        } else if !cloudKnown && hasSyncedBefore {
            mayTombstone = false
        }
        if alarm != nil { mayTombstone = false }

        return Assessment(
            mayWrite: mayWrite, mayTombstone: mayTombstone,
            storeRecreated: storeRecreated, seedOnly: seedOnly,
            mismatchAlarm: alarm)
    }
}
