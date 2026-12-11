// VlcDecodeTests.swift
//
// The VLC decoding switch (Eric, Dec 11, 2026 00:42 EST:
// "alright lets try it"). These pin the exact media-option
// spelling read from libvlc's videotoolbox module -
// :videotoolbox / :no-videotoolbox - so a later edit
// cannot quietly swap in a desktop option this kit does
// not have. Written, not run: no Xcode on the machine
// that wrote them.

import Foundation
import Testing
@testable import iptv_ios

struct VlcDecodeTests {

    @Test func autoStatesHardwareExplicitly() {
        #expect(VlcDecodeV2.options(mode: "auto", lowMemory: false)
            == [":videotoolbox"])
        // An unknown stored value is Auto, never a guess.
        #expect(VlcDecodeV2.options(mode: "banana", lowMemory: false)
            == [":videotoolbox"])
    }

    @Test func hardwareAndSoftware() {
        #expect(VlcDecodeV2.options(mode: "hardware", lowMemory: false)
            == [":videotoolbox", ":videotoolbox-hw-decoder-only"])
        #expect(VlcDecodeV2.options(mode: "software", lowMemory: false)
            == [":no-videotoolbox"])
    }

    @Test func lowMemoryFrameDroppingInEveryMode() {
        for mode in VlcDecodeV2.modes {
            let options = VlcDecodeV2.options(mode: mode, lowMemory: true)
            #expect(options.contains(":skip-frames"))
            #expect(options.contains(":drop-late-frames"))
            #expect(options.contains(":deinterlace=0"))
        }
        #expect(!VlcDecodeV2.options(mode: "auto", lowMemory: false)
            .contains(":skip-frames"))
    }

    @Test func storedModeRoundTripsAndDefaults() {
        let suite = "VlcDecodeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(VlcDecodeV2.currentMode(defaults: defaults) == "auto")
        defaults.set("software", forKey: AppSettingsKey.decodeMode)
        #expect(VlcDecodeV2.currentMode(defaults: defaults) == "software")
        defaults.set("banana", forKey: AppSettingsKey.decodeMode)
        #expect(VlcDecodeV2.currentMode(defaults: defaults) == "auto")
    }
}
