// PlaybackResumeV2Tests.swift
//
// Milestone 7 of the rebuild (docs/REBUILD.md B.5,
// A.7): the resume decisions both v2 film player
// models share. Pins the rules v1 kept as two inline
// copies: nothing saved at or before 5 seconds, a
// position within 10 seconds of the end deletes the
// row (finished), the player's duration wins when it
// is real and the catalog's stored duration is the
// fallback, and the seek target follows the same
// shape.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct PlaybackResumeV2Tests {

    // MARK: - Save / delete / none

    @Test func earlyPositionsSaveNothing() {
        #expect(PlaybackResumeV2.decision(
            position: 0, duration: 3600, fallbackDuration: 3600) == .none)
        #expect(PlaybackResumeV2.decision(
            position: 5, duration: 3600, fallbackDuration: 3600) == .none)
        #expect(PlaybackResumeV2.decision(
            position: .nan, duration: 3600, fallbackDuration: 3600) == .none)
    }

    @Test func midFilmSavesWithThePlayersDuration() {
        #expect(PlaybackResumeV2.decision(
            position: 600, duration: 3600, fallbackDuration: 3000)
            == .save(durationSeconds: 3600))
    }

    @Test func unknownPlayerDurationFallsBackToTheStoredOne() {
        // AVPlayer reports NaN / 0 while a stream is
        // still opening; the film's stored duration is
        // the decision's duration then.
        #expect(PlaybackResumeV2.decision(
            position: 600, duration: .nan, fallbackDuration: 3000)
            == .save(durationSeconds: 3000))
        #expect(PlaybackResumeV2.decision(
            position: 600, duration: 0, fallbackDuration: 3000)
            == .save(durationSeconds: 3000))
    }

    @Test func noDurationAnywhereStillSavesWithZero() {
        #expect(PlaybackResumeV2.decision(
            position: 600, duration: .nan, fallbackDuration: 0)
            == .save(durationSeconds: 0))
    }

    @Test func withinTenSecondsOfTheEndDeletes() {
        #expect(PlaybackResumeV2.decision(
            position: 3590, duration: 3600, fallbackDuration: 3600) == .delete)
        #expect(PlaybackResumeV2.decision(
            position: 3595, duration: 3600, fallbackDuration: 3600) == .delete)
        // Just outside the window still saves.
        #expect(PlaybackResumeV2.decision(
            position: 3589, duration: 3600, fallbackDuration: 3600)
            == .save(durationSeconds: 3600))
    }

    @Test func theEndWindowReadsTheFallbackWhenThePlayerHasNone() {
        #expect(PlaybackResumeV2.decision(
            position: 2995, duration: .nan, fallbackDuration: 3000) == .delete)
    }

    // MARK: - Seek target

    @Test func seekTargetIsTheSavedPositionMidFilm() {
        #expect(PlaybackResumeV2.seekTarget(
            savedPosition: 600, duration: 3600) == 600)
    }

    @Test func seekTargetRefusesEarlyFinishedAndUnknown() {
        #expect(PlaybackResumeV2.seekTarget(
            savedPosition: nil, duration: 3600) == nil)
        #expect(PlaybackResumeV2.seekTarget(
            savedPosition: 5, duration: 3600) == nil)
        #expect(PlaybackResumeV2.seekTarget(
            savedPosition: 3595, duration: 3600) == nil)
        #expect(PlaybackResumeV2.seekTarget(
            savedPosition: 600, duration: .nan) == nil)
        #expect(PlaybackResumeV2.seekTarget(
            savedPosition: 600, duration: 0) == nil)
    }
}
