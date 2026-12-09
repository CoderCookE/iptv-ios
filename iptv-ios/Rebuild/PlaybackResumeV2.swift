// PlaybackResumeV2.swift
//
// The resume decisions, pure — Milestone 7 of the
// rebuild (docs/REBUILD.md B.5, A.7). v1 kept these
// rules inline in each film player model (the AVPlayer
// one and the VLC one, as two copies that had to be
// kept in agreement by hand); here they are stated
// once, over plain values, and both v2 film models
// consult them:
//
//   - Nothing is saved before playback has really
//     started: a position of 5 seconds or less is not
//     a place worth resuming from.
//   - A position within 10 seconds of the end means
//     the film is finished: the resume row is DELETED,
//     not saved, so the film leaves Continue Watching.
//   - The duration the decision reads is the player's
//     own when it has one (finite and positive), else
//     the catalog's stored duration for the film.
//   - Seeking on Resume follows the same shape: only
//     a real position (> 5s) that is not within 10
//     seconds of a known end is sought to; anything
//     else starts from the beginning.
//
// Isolation-free (the BridgeTrackDescriptor pattern):
// the models call these from the main actor, the tests
// from anywhere, with no hop.

import Foundation

enum PlaybackResumeV2 {

    /// What one position report means for the resume
    /// row.
    enum Decision: Equatable {
        /// Too early to mean anything — write nothing.
        case none
        /// Save the position; the row's duration is the
        /// effective duration decided here (0 when no
        /// duration is known from either source).
        case save(durationSeconds: Double)
        /// Finished — delete the row.
        case delete
    }

    /// Decide from a position report. `duration` is
    /// the player's current duration (may be NaN, 0 or
    /// negative while a stream is still opening);
    /// `fallbackDuration` is the film's stored duration
    /// in seconds (0 when unknown).
    nonisolated static func decision(
        position: Double, duration: Double, fallbackDuration: Double
    ) -> Decision {
        guard position.isFinite, position > 5 else { return .none }
        let effective = duration.isFinite && duration > 0 ? duration : fallbackDuration
        if effective > 0, position >= effective - 10 { return .delete }
        return .save(durationSeconds: effective > 0 ? effective : 0)
    }

    /// The position to seek to when playback becomes
    /// ready, or nil to start from the beginning.
    /// `savedPosition` is the stored resume position
    /// (nil when there is none); `duration` is the
    /// player's duration for the loaded item.
    nonisolated static func seekTarget(
        savedPosition: Double?, duration: Double
    ) -> Double? {
        guard let savedPosition, savedPosition > 5 else { return nil }
        guard duration.isFinite, duration > 0,
              savedPosition < duration - 10 else { return nil }
        return savedPosition
    }
}
