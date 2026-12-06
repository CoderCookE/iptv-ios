// VpnMonitor.swift
//
// VPN detection — a heuristic, not a guarantee.
//
// iOS has no public API that answers "is any VPN connected on this
// device": NEVPNManager only reports VPN profiles this app itself
// manages, and this app manages none (and must not: there is no
// Network Extension entitlement here and no VPN of its own). So
// detection is the documented heuristic: enumerate the network
// interfaces and look for the tunnel interfaces a VPN brings up
// (utun / tun / ppp / ipsec), with the system proxy settings'
// per-interface scope as a secondary signal. A VPN that routes
// without a utun-style interface, or one iOS hides, reads as "not
// detected" — the UI says so plainly, and a locked source then
// stays locked with a plain message rather than failing silently
// in the player.
//
// The monitor watches for path changes (NWPathMonitor) and
// re-checks on a slow timer, so connecting a VPN while the app is
// open unlocks a locked source without reopening anything.

import Combine
import Foundation
import Network
import SystemConfiguration

@MainActor
final class VpnMonitor: ObservableObject {
    static let shared = VpnMonitor()

    /// The exact message shown when a VPN-restricted source is
    /// blocked. One constant so the Guide, On Demand, and both
    /// player view models all say the same thing.
    static let vpnRestrictedMessage = "This source is restricted to VPN — connect to a VPN to play it"

    @Published private(set) var isVpnDetected = false
    @Published private(set) var detectedInterfaces: [String] = []

    private var pathMonitor: NWPathMonitor?
    private var timer: Timer?

    private init() {
        evaluate()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
        monitor.start(queue: DispatchQueue(label: "iptv.vpnmonitor"))
        self.pathMonitor = monitor
        // Interfaces can appear without a path change worth
        // noticing (a VPN app toggling its tunnel), so re-check on
        // a slow timer too. 30 seconds is slow enough to be free
        // and fast enough to unlock a source shortly after the VPN
        // comes up.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
    }

    /// Re-read the interfaces now (e.g. after returning from the
    /// VPN app). The timer and path monitor already call this.
    func refresh() { evaluate() }

    /// Interface name prefixes a VPN tunnel brings up on iOS.
    /// utun is the one Network Extension VPNs use; tun / ppp /
    /// ipsec cover the older / IKEv2-style tunnels.
    private static let vpnInterfacePrefixes = ["utun", "tun", "ppp", "ipsec"]

    private func evaluate() {
        let interfaces = vpnInterfaces()
        detectedInterfaces = interfaces
        isVpnDetected = !interfaces.isEmpty
    }

    /// Names of the up tunnel interfaces right now, from
    /// getifaddrs, plus any scoped-proxy interface the system proxy
    /// settings name. Neither is authoritative — see the file
    /// header — but together they catch the VPNs iOS runs.
    private func vpnInterfaces() -> [String] {
        var found: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = current.pointee.ifa_flags
            let name = String(cString: current.pointee.ifa_name)
            if (flags & UInt32(IFF_UP)) != 0,
               Self.vpnInterfacePrefixes.contains(where: { name.hasPrefix($0) }),
               !found.contains(name) {
                found.append(name)
            }
            cursor = current.pointee.ifa_next
        }
        // Secondary signal: the system proxy settings scope proxies
        // per interface ("__SCOPED__" maps interface name -> proxy
        // dict). A tunnel interface named there is the same
        // evidence, from the other side.
        if let settings = CFNetworkCopySystemProxySettings() as? [String: Any],
           let scoped = settings["__SCOPED__"] as? [String: Any] {
            for name in scoped.keys
            where Self.vpnInterfacePrefixes.contains(where: { name.hasPrefix($0) })
                && !found.contains(name) {
                found.append(name)
            }
        }
        return found.sorted()
    }
}
