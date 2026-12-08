// AppearanceLoadGateTests.swift
//
// Tests for the "cached state wins on tab appearance" rule
// (see AppearanceLoadGate.swift). The gate is the one decision
// every tab's appearance task now consults, so the rule is
// pinned here with a counting fake loader, deterministically
// — no timers, no views:
//
//  - first appearance (nothing cached) loads;
//  - appearance with a cache for the same data version does
//    NOT reload, however many times it happens;
//  - a data-version change reloads exactly once, then caches
//    again;
//  - an un-marked (cancelled / incomplete) load does not count
//    as cached — the next appearance retries;
//  - reset forgets the cache.

import Testing
@testable import iptv_ios

struct AppearanceLoadGateTests {

    /// One appearance, driven exactly as the views drive the
    /// gate: ask, load if told to, mark on completion.
    private func appearance(_ gate: inout AppearanceLoadGate, version: String, loads: inout Int) {
        guard gate.shouldLoad(forKey: version) else { return }
        loads += 1
        gate.markLoaded(version)
    }

    @Test func firstAppearanceLoads() {
        var gate = AppearanceLoadGate()
        #expect(gate.shouldLoad(forKey: "v1"))
        #expect(gate.loadedKey == nil)
    }

    @Test func appearanceWithCachePerformsNoReload() {
        var gate = AppearanceLoadGate()
        var loads = 0
        appearance(&gate, version: "v1", loads: &loads)
        appearance(&gate, version: "v1", loads: &loads)
        appearance(&gate, version: "v1", loads: &loads)
        #expect(loads == 1)
        #expect(gate.loadedKey == "v1")
    }

    @Test func appearanceAfterVersionChangeReloadsOnce() {
        var gate = AppearanceLoadGate()
        var loads = 0
        appearance(&gate, version: "v1", loads: &loads)
        appearance(&gate, version: "v2", loads: &loads)
        #expect(loads == 2)
        appearance(&gate, version: "v2", loads: &loads)
        appearance(&gate, version: "v2", loads: &loads)
        #expect(loads == 2)
        #expect(gate.loadedKey == "v2")
    }

    @Test func unmarkedLoadIsRetriedOnNextAppearance() {
        var gate = AppearanceLoadGate()
        // A load that started but never marked (cancelled
        // mid-flight, as a tab switch cancels a .task) must not
        // count as cached.
        #expect(gate.shouldLoad(forKey: "v1"))
        #expect(gate.shouldLoad(forKey: "v1"))
        gate.markLoaded("v1")
        #expect(!gate.shouldLoad(forKey: "v1"))
    }

    @Test func resetForgetsTheCache() {
        var gate = AppearanceLoadGate()
        gate.markLoaded("v1")
        #expect(!gate.shouldLoad(forKey: "v1"))
        gate.reset()
        #expect(gate.loadedKey == nil)
        #expect(gate.shouldLoad(forKey: "v1"))
    }
}
