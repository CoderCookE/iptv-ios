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

    /// Build the pending write for one position report
    /// over a film's play data, or nil when the report
    /// decides .none. The film models (AVPlayer and
    /// VLC) both save through this, so the row a
    /// position produces is the same whichever engine
    /// played the film.
    nonisolated static func write(
        for data: FilmPlayDataV2, position: Double, duration: Double
    ) -> ResumeWriteV2? {
        switch decision(
            position: position, duration: duration,
            fallbackDuration: Double(data.durationSec)) {
        case .none:
            return nil
        case .delete:
            return .delete(key: data.filmKey)
        case .save(let durationSeconds):
            return .save(
                key: data.filmKey, positionSeconds: position,
                durationSeconds: durationSeconds,
                title: data.title, year: data.year,
                posterURL: data.posterURL, group: data.group)
        }
    }
}

/// One resume write, as a value: a film model builds
/// it from the player's live position on the main
/// actor; PlaybackService performs it on its own
/// context.
enum ResumeWriteV2 {
    case save(key: String, positionSeconds: Double, durationSeconds: Double,
              title: String, year: Int, posterURL: String, group: String)
    case delete(key: String)

    func perform(_ service: PlaybackService) async {
        switch self {
        case .save(let key, let position, let duration, let title, let year, let posterURL, let group):
            _ = await service.saveResume(
                key: key, positionSeconds: position, durationSeconds: duration,
                title: title, year: year, posterURL: posterURL, group: group)
        case .delete(let key):
            _ = await service.deleteResume(forKey: key)
        }
    }
}

/// Mid-play stall, as a decision: the playhead has not
/// advanced for a full minute while the player says it
/// is trying to play. Generous on purpose - a 2015 TV
/// proxying a slow host buffers in long breaths, and
/// killing a working buffer manufactures the failure.
/// Paused is never a stall, and a seek (position jumps)
/// resets the clock at the caller.
nonisolated enum ImportedStallV2 {
    static let seconds = 60.0
    static func isStalled(
        position: Double, lastPosition: Double,
        secondsSinceProgress: Double, intendedPlaying: Bool
    ) -> Bool {
        intendedPlaying && position.isFinite
            && abs(position - lastPosition) < 0.5
            && secondsSinceProgress >= seconds
    }
}
