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
// Everything shown is what the heuristic itself observes: tunnel
// interface names, their type, and the addresses getifaddrs
// reports for them, plus what the current NWPath reports. iOS
// exposes no VPN server name, profile name, or credential here,
// so none is shown — there is nothing to show.
//
// The monitor watches for path changes (NWPathMonitor) and
// re-checks on a slow timer, so connecting a VPN while the app is
// open unlocks a locked source without reopening anything.
// "Check again" in Settings re-runs the same detection on demand.

import Combine
import Foundation
import Network
import SystemConfiguration

/// One tunnel interface the heuristic found, with what was
/// actually observed about it: its type, the addresses assigned
/// to it right now, and which signal(s) spotted it.
struct VpnInterfaceDetail: Identifiable, Equatable {
    var id: String { name }
    let name: String
    /// "utun", "tun", "ipsec", or "ppp".
    let kind: String
    let kindLabel: String
    /// IPv4 / IPv6 addresses getifaddrs reports for this
    /// interface, if any. Empty means none was assigned.
    let addresses: [String]
    /// Spotted by the getifaddrs tunnel-interface scan.
    let seenViaTunnelScan: Bool
    /// Named in the system proxy settings' per-interface scope.
    let seenViaProxySettings: Bool
}

@MainActor
final class VpnMonitor: ObservableObject {
    static let shared = VpnMonitor()

    /// The exact message shown when a VPN-restricted source is
    /// blocked. One constant so the Guide, On Demand, and both
    /// player view models all say the same thing.
    static let vpnRestrictedMessage = "This source is restricted to VPN — connect to a VPN to play it"

    @Published private(set) var isVpnDetected = false
    @Published private(set) var detectedInterfaces: [String] = []
    /// Per-interface detail for every detected tunnel interface.
    @Published private(set) var interfaceDetails: [VpnInterfaceDetail] = []
    /// True while a manual "Check again" is showing its brief
    /// checking state, so the tap always has visible feedback
    /// even when the result is unchanged.
    @Published private(set) var isChecking = false
    /// When detection last ran — manual check, path change, or
    /// the 30-second timer. Nil only before the first run.
    @Published private(set) var lastChecked: Date?
    /// What the current network path reports, e.g.
    /// "Connected · Wi-Fi" or "Connected · Cellular · Expensive".
    @Published private(set) var pathSummary = "Unknown"
    /// Interface names the current path lists as available
    /// (e.g. en0, pdp_ip0). The first is not necessarily the one
    /// carrying traffic — iOS does not expose a primary
    /// interface — so these are shown as "available", not "in use".
    @Published private(set) var pathInterfaceNames: [String] = []

    private var pathMonitor: NWPathMonitor?
    private var timer: Timer?
    /// Guards the delayed end of the checking state so a stale
    /// task cannot clear a newer check's spinner.
    private var checkGeneration = 0

    private init() {
        evaluate()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.updatePath(path)
                self?.evaluate()
            }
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

    /// Re-run detection now (e.g. the "Check again" button) and
    /// show a brief checking state. Detection itself is a fast
    /// synchronous interface scan, so without the visible state
    /// a tap that finds nothing new looks like it did nothing:
    /// the spinner and the updated "last checked" time are the
    /// feedback that the check actually ran. Taps while a check
    /// is already showing are ignored.
    func refresh() {
        guard !isChecking else { return }
        isChecking = true
        checkGeneration += 1
        let generation = checkGeneration
        evaluate()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if generation == self.checkGeneration {
                self.isChecking = false
            }
        }
    }

    /// Interface name prefixes a VPN tunnel brings up on iOS.
    /// utun is the one Network Extension VPNs use; tun / ppp /
    /// ipsec cover the older / IKEv2-style tunnels.
    private static let vpnInterfacePrefixes = ["utun", "tun", "ppp", "ipsec"]

    private static func kindLabel(for kind: String) -> String {
        switch kind {
        case "utun": return "Network Extension tunnel"
        case "tun": return "Tunnel"
        case "ipsec": return "IKEv2 / IPsec tunnel"
        case "ppp": return "PPP tunnel"
        default: return "Tunnel"
        }
    }

    private func evaluate() {
        let details = vpnInterfaceDetails()
        interfaceDetails = details
        detectedInterfaces = details.map(\.name)
        isVpnDetected = !details.isEmpty
        lastChecked = Date()
    }

    /// What the current network path reports, in plain words.
    private func updatePath(_ path: NWPath) {
        var types: [String] = []
        if path.usesInterfaceType(.wifi) { types.append("Wi-Fi") }
        if path.usesInterfaceType(.cellular) { types.append("Cellular") }
        if path.usesInterfaceType(.wiredEthernet) { types.append("Ethernet") }
        if path.usesInterfaceType(.loopback) { types.append("Loopback") }
        if path.usesInterfaceType(.other) { types.append("Other") }
        let status: String
        switch path.status {
        case .satisfied: status = "Connected"
        case .unsatisfied: status = "No connection"
        case .requiresConnection: status = "Needs connection"
        @unknown default: status = "Unknown"
        }
        var summary = types.isEmpty ? status : "\(status) · \(types.joined(separator: ", "))"
        if path.isExpensive { summary += " · Expensive" }
        if path.isConstrained { summary += " · Low Data Mode" }
        pathSummary = summary
        pathInterfaceNames = path.availableInterfaces.map(\.name).sorted()
    }

    /// Detail for every tunnel interface up right now: the
    /// getifaddrs scan finds the up tunnel interfaces and their
    /// addresses, and the system proxy settings' per-interface
    /// scope adds any tunnel interface named there. Neither is
    /// authoritative — see the file header — but together they
    /// catch the VPNs iOS runs.
    private func vpnInterfaceDetails() -> [VpnInterfaceDetail] {
        var tunnelNames: [String] = []
        var addressesByInterface: [String: [String]] = [:]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let current = cursor {
                let flags = current.pointee.ifa_flags
                let name = String(cString: current.pointee.ifa_name)
                if (flags & UInt32(IFF_UP)) != 0,
                   Self.vpnInterfacePrefixes.contains(where: { name.hasPrefix($0) }),
                   !tunnelNames.contains(name) {
                    tunnelNames.append(name)
                }
                if let addr = current.pointee.ifa_addr {
                    let family = addr.pointee.sa_family
                    if family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6) {
                        let length = family == sa_family_t(AF_INET)
                            ? socklen_t(MemoryLayout<sockaddr_in>.size)
                            : socklen_t(MemoryLayout<sockaddr_in6>.size)
                        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(addr, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let address = String(cString: buffer)
                            if !addressesByInterface[name, default: []].contains(address) {
                                addressesByInterface[name, default: []].append(address)
                            }
                        }
                    }
                }
                cursor = current.pointee.ifa_next
            }
        }
        // Secondary signal: the system proxy settings scope proxies
        // per interface ("__SCOPED__" maps interface name -> proxy
        // dict). A tunnel interface named there is the same
        // evidence, from the other side.
        var proxyScopedNames: [String] = []
        if let settings = CFNetworkCopySystemProxySettings() as? [String: Any],
           let scoped = settings["__SCOPED__"] as? [String: Any] {
            for name in scoped.keys
            where Self.vpnInterfacePrefixes.contains(where: { name.hasPrefix($0) })
                && !proxyScopedNames.contains(name) {
                proxyScopedNames.append(name)
            }
        }
        let allNames = (tunnelNames + proxyScopedNames.filter { !tunnelNames.contains($0) }).sorted()
        return allNames.map { name in
            let kind = Self.vpnInterfacePrefixes.first(where: { name.hasPrefix($0) }) ?? "tun"
            return VpnInterfaceDetail(
                name: name,
                kind: kind,
                kindLabel: Self.kindLabel(for: kind),
                addresses: addressesByInterface[name] ?? [],
                seenViaTunnelScan: tunnelNames.contains(name),
                seenViaProxySettings: proxyScopedNames.contains(name)
            )
        }
    }
}
