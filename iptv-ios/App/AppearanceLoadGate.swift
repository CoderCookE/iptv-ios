// AppearanceLoadGate.swift
//
// "Cached state wins on tab appearance" — the decision, in one
// tiny testable value (see AppearanceLoadGateTests).
//
// Every tab's .task runs again on EVERY appearance — a tab
// switch back, a sheet dismissing, the app returning to the
// foreground. Unguarded, those tasks re-ran real work each
// time: the Guide's launch task bumped its refresh epoch
// (forcing a full rescan) and its rebuild rescanned even when
// nothing had changed; On Demand re-ran its projection
// backfill and every TMDB rail load; the TV guide re-ran its
// missing-source load. The user saw spinners on every tab
// switch over content that was already loaded.
//
// The rule the views now follow, via this gate: an
// appearance-triggered load runs only when the data version
// (a key the view already computes — the Guide's derivedKey,
// On Demand's derivedKey, a fixed key for once-per-lifetime
// work) differs from the version last loaded. First ever
// appearance loads; a data-version change (a finished refresh,
// a profile switch, a filter/signature change, an enable
// toggle — all of which already change those keys) reloads
// once; every other appearance shows the cached state as-is.
// Explicit Refresh / pull-to-refresh never consult the gate.
//
// Platform-free on purpose: the TV target uses it too.

import Foundation

struct AppearanceLoadGate {
    /// The data version the last completed load was for.
    private(set) var loadedKey: String?

    /// True when an appearance load for `key` should run: no
    /// load has completed for this version yet.
    func shouldLoad(forKey key: String) -> Bool {
        loadedKey != key
    }

    /// Record a completed load for `key`. Call only after the
    /// load actually finished — a cancelled load must not mark,
    /// so the next appearance retries it.
    mutating func markLoaded(_ key: String) {
        loadedKey = key
    }

    /// Forget the loaded version (the next appearance loads).
    mutating func reset() {
        loadedKey = nil
    }
}
