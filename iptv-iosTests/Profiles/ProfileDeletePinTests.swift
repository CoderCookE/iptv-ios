// ProfileDeletePinTests.swift - written, not run.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct ProfileDeletePinTests {
    @Test func lockedStandardAsksItsOwnOrParent() {
        let r = ProfilePinV2.deleteRequirement(
            kind: .standard, targetLocked: true, parentPinSet: true)
        #expect(r == .profileOrParent)
        #expect(ProfilePinV2.deleteAllows(r, profilePinMatches: true, parentPinMatches: false))
        #expect(ProfilePinV2.deleteAllows(r, profilePinMatches: false, parentPinMatches: true))
        #expect(!ProfilePinV2.deleteAllows(r, profilePinMatches: false, parentPinMatches: false))
    }
    @Test func kidsAsksParentNeverTheKidsOwn() {
        let r = ProfilePinV2.deleteRequirement(
            kind: .kids, targetLocked: true, parentPinSet: true)
        #expect(r == .parent)
        #expect(!ProfilePinV2.deleteAllows(r, profilePinMatches: true, parentPinMatches: false))
        #expect(ProfilePinV2.deleteAllows(r, profilePinMatches: false, parentPinMatches: true))
        // No parent PIN on the device: no delete offered.
        #expect(!ProfilePinV2.deleteOffered(kind: .kids, parentPinSet: false))
        #expect(ProfilePinV2.deleteOffered(kind: .standard, parentPinSet: false))
    }
    @Test func unlockedStandardKeepsPlainConfirmation() {
        #expect(ProfilePinV2.deleteRequirement(
            kind: .standard, targetLocked: false, parentPinSet: true) == .none)
    }
}
