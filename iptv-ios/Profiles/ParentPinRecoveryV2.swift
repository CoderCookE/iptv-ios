// ParentPinRecoveryV2.swift
//
// PRD #6 question 1: forgotten parent PIN resets from a
// standard profile after device authentication, phone
// first. tvOS has no Face ID / device passcode prompt an
// app can call, so the TV says to reset on the phone -
// the salted hash syncs and the TV follows.

import Foundation
#if os(iOS)
import LocalAuthentication
#endif

enum ParentPinRecoveryV2 {
    nonisolated static func changeAllowed(
        pinSet: Bool, currentMatches: Bool, newPinValid: Bool
    ) -> Bool {
        newPinValid && (!pinSet || currentMatches)
    }
    /// True only after the device itself says yes.
    static func authenticateDevice() async -> Bool {
        #if os(iOS)
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &error) else { return false }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Reset the parent PIN") { ok, _ in
                continuation.resume(returning: ok)
            }
        }
        #else
        return false
        #endif
    }
}
