// VpnMonitor.swift
//
// VPN detection — a heuristic, not a guarantee, and now a
// *distinguishing* one: a real managed VPN vs Apple Private Relay.
//
// The problem with the old check: it counted any up tunnel
// interface (utun / tun / ppp / ipsec) as "VPN detected". Apple
// Private Relay — and other system services — also leave utun
// interfaces up (Eric's phone showed ipsec0 + utun0–utun4 with
// Private Relay on and no VPN connected), so the old check said
// "VPN detected" when there was no VPN at all. Private Relay is
// not even a packet tunnel: it is an application-layer MASQUE
// proxy built into WebKit / URLSession / mDNSResponder. It brings
// up no tunnel that carries the device's traffic, but its utun
// interfaces are still enumerable with getifaddrs.
//
// What iOS actually allows, and what this file uses:
//
// 1. System proxy settings (`__SCOPED__`). A real, active VPN's
//    tunnel interface is scoped by the system (proxy / DNS
//    settings are applied per interface when the tunnel comes
//    up). Dormant system utun interfaces — Private Relay's
//    included — are not scoped. This is the discriminator other
//    VPN detectors use for exactly this false positive: evaluate
//    the scoped settings, not the raw getifaddrs list.
// 2. A tunnel-assigned IPv4 address. A packet-tunnel VPN
//    (WireGuard, OpenVPN, IKEv2) assigns its tunnel interface an
//    IPv4 address to route through. Private Relay's utun
//    interfaces carry only link-local IPv6 (fe80::/10) — and at
//    most a ULA (fd00::/8) — never a tunnel IPv4 address.
//    169.254/16 link-local IPv4 does not count.
// 3. NETunnelProviderManager `loadAllFromPreferences` plus
//    NEVPNManager.shared().loadFromPreferences (NEVPNManager has
//    no loadAllFromPreferences — that class method lives only on
//    NETunnelProviderManager). Apple documents that an app's view
//    of the Network Extension preferences is limited to the
//    configurations *that app itself* created — and this app
//    creates none, and must not (no Network Extension
//    entitlement, no VPN of its own). So this check can only ever
//    *confirm* a managed VPN (a connected manager, e.g. one a
//    managed profile associated with this app via VPNSubType);
//    an empty result proves nothing about the device's other
//    VPNs. It is run anyway, and an NEVPNStatusDidChange
//    notification re-runs the whole evaluation when any VPN's
//    status changes.
//
// Classification, per tunnel interface:
// - "Managed VPN": named in the system proxy settings' scope,
//   or carrying a tunnel-assigned IPv4 address.
// - "System tunnel": anything else — up, but with neither
//   signal. Shown as most often Apple Private Relay.
//
// Overall state is one of three:
// - `.managedVpn` — at least one interface classified as a
//   managed VPN, or a connected NEVPN/NETunnelProvider manager.
//   Green dot. VPN-only sources unlock.
// - `.relayOnly` — tunnel interfaces are up, but none looks
//   like a managed VPN. Amber dot. VPN-only sources stay locked:
//   Private Relay alone must NOT unlock them.
// - `.none` — no tunnel interfaces at all. Red dot.
//
// Limits, stated plainly in the UI too: a real VPN that sets
// neither scoped proxy settings nor a tunnel IPv4 address reads
// as `.relayOnly`, and its sources stay locked with a plain
// message rather than failing silently in the player. iOS
// exposes no VPN server name, profile name, or "Private Relay
// is on" API to a normal app, so the "most often Apple Private
// Relay" label is an inference from the missing signals, not a
// fact iOS reports. There is no way to do better from inside
// the sandbox — the alternative would be asking the user to
// confirm, which the UI does not do either.
//
// Everything shown is what the heuristic itself observes:
// tunnel interface names, their type, the addresses getifaddrs
// reports for them, and what the current NWPath reports.
//
// The monitor watches for path changes (NWPathMonitor) and
// re-checks on a slow timer, so connecting a VPN while the app
// is open unlocks a locked source without reopening anything.
// "Check again" in Settings re-runs the same detection on demand.

import Combine
import Foundation
import Network
#if os(iOS)
import NetworkExtension
import SystemConfiguration
#endif // os(iOS)

/// How one tunnel interface was classified. See the file header
/// for what each signal means and why neither is conclusive
/// on its own.
nonisolated enum VpnInterfaceClassification: Equatable {
    /// Named in the system proxy settings' scope, or carrying a
    /// tunnel-assigned IPv4 address — evidence of a real,
    /// managed VPN tunnel.
    case managedVpn
    /// Up, but with neither managed-VPN signal — a system tunnel,
    /// most often Apple Private Relay.
    case systemTunnel

    var label: String {
        switch self {
        case .managedVpn: return "Managed VPN"
        case .systemTunnel: return "System tunnel"
        }
    }
}

/// The three states the VPN section can be in. The green dot
/// means `.managedVpn` only — never Private Relay alone.
nonisolated enum VpnState: Equatable {
    /// No tunnel interfaces at all.
    case none
    /// Tunnel interfaces are up, but none looks like a managed
    /// VPN — usually Apple Private Relay.
    case relayOnly
    /// A real managed VPN is running.
    case managedVpn
}

/// One tunnel interface the heuristic found, with what was
/// actually observed about it: its type, the addresses assigned
/// to it right now, which signal(s) spotted it, and how it was
/// classified (managed VPN vs system tunnel) and why.
nonisolated struct VpnInterfaceDetail: Identifiable, Equatable {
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
    /// Managed VPN vs system tunnel (most often Private Relay).
    let classification: VpnInterfaceClassification
    /// Plain words for why this interface got its
    /// classification, shown in the VPN section.
    let classificationReason: String
}

// tvOS: the real detector needs NetworkExtension and the system
// proxy settings, neither of which exists on tvOS — there is
// no VPN-management API and no VPN settings UI on Apple TV.
// The stub below reports "no VPN", so a VPN-only source is
// refused with the same plain message as on iPhone, instead
// of failing silently in the player.
#if os(iOS)
@MainActor
final class VpnMonitor: ObservableObject {
    static let shared = VpnMonitor()

    /// The exact message shown when a VPN-restricted source is
    /// blocked. One constant so the Guide, On Demand, and both
    /// player view models all say the same thing.
    static let vpnRestrictedMessage = "This source is restricted to VPN — connect to a VPN to play it"

    /// The distinguished state: managed VPN, Private Relay only,
    /// or nothing. This is the source of truth; `isVpnDetected`
    /// below is derived from it.
    @Published private(set) var vpnState: VpnState = .none

    /// True only for a real managed VPN — never for Private
    /// Relay alone. Every existing gating call site (Guide,
    /// On Demand, both player view models, playlist subtitles)
    /// reads this, so Private Relay no longer unlocks a
    /// VPN-only source.
    var isVpnDetected: Bool { vpnState == .managedVpn }

    /// True when tunnel interfaces are up but none looks like a
    /// managed VPN — the "Apple Private Relay only" state.
    var isPrivateRelayOnly: Bool { vpnState == .relayOnly }

    @Published private(set) var detectedInterfaces: [String] = []
    /// Per-interface detail for every detected tunnel interface.
    @Published private(set) var interfaceDetails: [VpnInterfaceDetail] = []
    /// Localised descriptions of connected VPN configurations
    /// this app can see via NEVPNManager /
    /// NETunnelProviderManager. This app creates none, so this is
    /// normally empty — it can only ever confirm a managed VPN,
    /// never enumerate the device's VPNs. Shown when non-empty.
    @Published private(set) var managedConfigNames: [String] = []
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
    /// NEVPNStatusDidChange observer, re-running the evaluation
    /// when any VPN's status changes.
    private var statusObserver: NSObjectProtocol?
    /// Connected managers seen via NEVPNManager, kept apart
    /// from the NETunnelProviderManager half so the two async
    /// loads can merge without clobbering each other.
    private var nevpnConnectedNames: [String] = []
    private var tunnelProviderConnectedNames: [String] = []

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
        // Any VPN's status change re-runs the evaluation, so a
        // managed VPN coming up unlocks a locked source without
        // reopening anything. The notification fires for VPN
        // connections generally, not just this app's (this app
        // has none of its own).
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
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
        // A manual check always stamps the time — that is the
        // feedback the button exists for — even when evaluate()
        // found nothing new and so did not move it (see there).
        lastChecked = Date()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if generation == self.checkGeneration {
                self.isChecking = false
            }
        }
    }

    /// Interface name prefixes a VPN tunnel brings up on iOS.
    /// utun is the one Network Extension VPNs use; tun / ppp /
    /// ipsec cover the older / IKEv2-style tunnels. Private
    /// Relay and other system services also leave utun (and
    /// sometimes ipsec) interfaces up — which is why the prefix
    /// alone is not evidence of a VPN, and classification below
    /// needs the scoped-settings / tunnel-IPv4 signals.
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
        // Publish-on-change only. @Published fires objectWillChange
        // on EVERY set, even an identical one, and this monitor is
        // observed by the Guide (and Settings, and the channel
        // detail sheet): the old unconditional sets — above all
        // lastChecked = Date(), which differs by construction —
        // re-ran every observing body on every NWPathMonitor
        // update, every NEVPNStatusDidChange, and every 30-second
        // timer tick, and each Guide body pass re-diffed its full
        // channel list. Instruments showed that churn as a
        // frame-rate observer-flush loop on the main thread.
        // Detection results are unchanged; only the notifications
        // for results that did not change are gone. lastChecked
        // still moves whenever anything actually changed, and
        // refresh() stamps it unconditionally (below), so the
        // Settings "last checked" feedback is preserved.
        let oldDetails = interfaceDetails
        let oldNames = detectedInterfaces
        let oldState = vpnState
        let details = vpnInterfaceDetails()
        if interfaceDetails != details { interfaceDetails = details }
        let names = details.map(\.name)
        if detectedInterfaces != names { detectedInterfaces = names }
        recomputeState()
        if interfaceDetails != oldDetails || detectedInterfaces != oldNames || vpnState != oldState {
            lastChecked = Date()
        }
        refreshManagedConfigs()
    }

    /// The one place `vpnState` is set from: a connected manager
    /// this app can see, or any interface classified as a
    /// managed VPN, wins; tunnel interfaces with no managed
    /// signal are Private Relay only; no interfaces at all is
    /// no VPN.
    private func recomputeState() {
        // Same publish-on-change rule as evaluate(): assigning the
        // state it already holds must not notify observers.
        let newState: VpnState
        if !managedConfigNames.isEmpty {
            newState = .managedVpn
        } else if interfaceDetails.contains(where: { $0.classification == .managedVpn }) {
            newState = .managedVpn
        } else {
            newState = interfaceDetails.isEmpty ? .none : .relayOnly
        }
        if vpnState != newState { vpnState = newState }
    }

    /// Ask NetworkExtension for the VPN configurations this app
    /// can see. Per Apple's documentation the app's view is
    /// limited to the configurations it created itself — this
    /// app creates none — so an empty result is expected and
    /// proves nothing. A connected manager here is definitive
    /// managed-VPN evidence, and it upgrades the state; it can
    /// never downgrade it, so a failed or empty load leaves the
    /// interface classification standing.
    private func refreshManagedConfigs() {
        // NEVPNManager has no loadAllFromPreferences — that class
        // method lives only on NETunnelProviderManager. The
        // NEVPNManager equivalent is the shared manager's
        // instance loadFromPreferences, which loads the app's own
        // configuration (this app has none) and reports its
        // connection status; its completion takes only an error,
        // not a managers array.
        NEVPNManager.shared().loadFromPreferences { [weak self] _ in
            let manager = NEVPNManager.shared()
            let connected = manager.connection.status == .connected
                ? [manager.localizedDescription].compactMap { $0 }
                : []
            Task { @MainActor in
                guard let self else { return }
                self.nevpnConnectedNames = connected
                self.mergeManagedConfigNames()
            }
        }
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            let connected = (managers ?? [])
                .filter { $0.connection.status == .connected }
                .compactMap(\.localizedDescription)
            Task { @MainActor in
                guard let self else { return }
                self.tunnelProviderConnectedNames = connected
                self.mergeManagedConfigNames()
            }
        }
    }

    private func mergeManagedConfigNames() {
        // Publish-on-change, like evaluate(): the two async loads
        // land here on every evaluation, usually with the same
        // (empty) result as last time.
        let merged = Array(Set(nevpnConnectedNames + tunnelProviderConnectedNames)).sorted()
        if managedConfigNames != merged { managedConfigNames = merged }
        recomputeState()
    }

    /// What the current network path reports, in plain words.
    /// `Network.NWPath`, fully qualified: the bare `NWPath`
    /// is ambiguous — both `Network` and `SystemConfiguration`
    /// vend a type of that name in this SDK — and the path a
    /// `NWPathMonitor` hands over is the Network one.
    private func updatePath(_ path: Network.NWPath) {
        var types: [String] = []
        // Fully qualified: the bare `.cellular` member could not
        // be inferred from context, so every interface type here
        // names NWInterface.InterfaceType explicitly.
        if path.usesInterfaceType(NWInterface.InterfaceType.wifi) { types.append("Wi-Fi") }
        if path.usesInterfaceType(NWInterface.InterfaceType.cellular) { types.append("Cellular") }
        if path.usesInterfaceType(NWInterface.InterfaceType.wiredEthernet) { types.append("Ethernet") }
        if path.usesInterfaceType(NWInterface.InterfaceType.loopback) { types.append("Loopback") }
        if path.usesInterfaceType(NWInterface.InterfaceType.other) { types.append("Other") }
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
        // Publish-on-change, like evaluate(): NWPathMonitor can
        // deliver the same path repeatedly, and each unconditional
        // set re-ran every observing view's body.
        if pathSummary != summary { pathSummary = summary }
        let names = path.availableInterfaces.map(\.name).sorted()
        if pathInterfaceNames != names { pathInterfaceNames = names }
    }

    /// Detail for every tunnel interface up right now, with its
    /// managed-VPN vs system-tunnel classification. The
    /// getifaddrs scan finds the up tunnel interfaces and their
    /// addresses, and the system proxy settings' per-interface
    /// scope adds any tunnel interface named there. An interface
    /// counts as a managed VPN only when it is scoped, or when
    /// it carries a tunnel-assigned IPv4 address (a real packet
    /// tunnel assigns one; Private Relay's utun interfaces carry
    /// only link-local IPv6, and at most a ULA). The interface
    /// kind alone — utun, or even ipsec — is not evidence: Eric's
    /// phone showed ipsec0 + utun0–utun4 with Private Relay on
    /// and no VPN connected, and none of them was scoped or
    /// carried a tunnel IPv4 address.
    private func vpnInterfaceDetails() -> [VpnInterfaceDetail] {
        var tunnelNames: [String] = []
        var addressesByInterface: [String: [String]] = [:]
        var ipv4ByInterface: [String: [String]] = [:]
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
                            // A tunnel-assigned IPv4 address is
                            // managed-VPN evidence. Link-local
                            // 169.254/16 is not an assignment —
                            // it is what an interface gets when
                            // nothing assigned it one.
                            if family == sa_family_t(AF_INET),
                               !address.hasPrefix("169.254."),
                               address != "0.0.0.0",
                               !ipv4ByInterface[name, default: []].contains(address) {
                                ipv4ByInterface[name, default: []].append(address)
                            }
                        }
                    }
                }
                cursor = current.pointee.ifa_next
            }
        }
        // Secondary signal: the system proxy settings scope proxies
        // per interface ("__SCOPED__" maps interface name -> proxy
        // dict). A tunnel interface named there is scoped by the
        // system when its tunnel comes up; dormant system utun
        // interfaces — Private Relay's included — are not.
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
            let isScoped = proxyScopedNames.contains(name)
            let tunnelIPv4 = ipv4ByInterface[name] ?? []
            let classification: VpnInterfaceClassification
            let reason: String
            if isScoped {
                classification = .managedVpn
                reason = "Named in the system proxy settings for this interface"
            } else if let firstIPv4 = tunnelIPv4.first {
                classification = .managedVpn
                reason = "Carries a tunnel-assigned IPv4 address (\(firstIPv4))"
            } else {
                classification = .systemTunnel
                reason = "No scoped proxy settings and no tunnel IPv4 address — a system tunnel, most often Apple Private Relay"
            }
            return VpnInterfaceDetail(
                name: name,
                kind: kind,
                kindLabel: Self.kindLabel(for: kind),
                addresses: addressesByInterface[name] ?? [],
                seenViaTunnelScan: tunnelNames.contains(name),
                seenViaProxySettings: isScoped,
                classification: classification,
                classificationReason: reason
            )
        }
    }
}

#else
// tvOS (Dec 10, 2026 - Eric, real Apple TV: "the VPN
// detection on the AppleTV version doesn't seem to do
// anything"). It literally did nothing: this was a stub,
// refresh() empty, always .none, written when "Apple TV
// has no VPN" was true. tvOS 17+ has system VPN apps and
// our target is 26, so detection is real now, with the
// signals tvOS allows: getifaddrs tunnel interfaces and
// tunnel-assigned IPv4, refreshed on path change, a slow
// timer, and Check again. What tvOS does NOT give us:
// NetworkExtension config visibility or the iOS scoped-
// proxy discriminator, so a VPN that assigns no tunnel
// IPv4 reads as a system tunnel, and the UI says "cannot
// tell" rather than a confident off. Detection and
// status only - no routing, no evasion, interface names
// stay on device, nothing synced or proxy-logged.
@MainActor
final class VpnMonitor: ObservableObject {
    static let shared = VpnMonitor()
    static let vpnRestrictedMessage = "This source is restricted to VPN — connect to a VPN to play it"
    @Published private(set) var vpnState: VpnState = .none
    var isVpnDetected: Bool { vpnState == .managedVpn }
    var isPrivateRelayOnly: Bool { vpnState == .relayOnly }
    @Published private(set) var detectedInterfaces: [String] = []
    @Published private(set) var interfaceDetails: [VpnInterfaceDetail] = []
    @Published private(set) var managedConfigNames: [String] = []
    @Published private(set) var isChecking = false
    @Published private(set) var lastChecked: Date?
    @Published private(set) var pathSummary = "Unknown"
    @Published private(set) var pathInterfaceNames: [String] = []
    private var pathMonitor: NWPathMonitor?
    private var timer: Timer?

    private init() {
        evaluate()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.pathSummary = path.status == .satisfied
                    ? "Connected" : "No connection"
                self?.pathInterfaceNames = path.availableInterfaces.map(\.name).sorted()
                self?.evaluate()
            }
        }
        monitor.start(queue: DispatchQueue(label: "iptv.vpnmonitor.tv"))
        pathMonitor = monitor
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
    }

    func refresh() {
        guard !isChecking else { return }
        isChecking = true
        evaluate()
        lastChecked = Date()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self.isChecking = false
        }
    }

    private func evaluate() {
        let details = VpnInterfaceScanV2.details()
        if interfaceDetails != details {
            interfaceDetails = details
            detectedInterfaces = details.map(\.name)
            lastChecked = Date()
        }
        let state = VpnClassificationV2.state(details: details)
        if vpnState != state { vpnState = state }
    }
}
#endif // os(iOS)


/// Pure VPN classification, shared wording (Dec 10,
/// 2026): a tunnel-assigned IPv4 is managed-VPN
/// evidence; a tunnel without one is a system tunnel
/// we cannot call; none seen is none seen - never a
/// confident "off" from a check that cannot see all.
nonisolated enum VpnClassificationV2 {
    static let prefixes = ["utun", "tun", "ppp", "ipsec"]
    static func isTunnel(_ name: String) -> Bool {
        prefixes.contains { name.hasPrefix($0) }
    }
    static func isTunnelIPv4(_ address: String) -> Bool {
        !address.hasPrefix("169.254.") && address != "0.0.0.0"
            && !address.contains(":")
    }
    static func state(details: [VpnInterfaceDetail]) -> VpnState {
        if details.contains(where: { $0.classification == .managedVpn }) {
            return .managedVpn
        }
        return details.isEmpty ? .none : .relayOnly
    }
    static func statusLine(_ state: VpnState) -> String {
        switch state {
        case .managedVpn: return "VPN-like tunnel active"
        case .relayOnly: return "Tunnel interfaces up, none clearly a VPN - cannot tell"
        case .none: return "No VPN tunnel seen"
        }
    }
}

/// getifaddrs tunnel scan (the tvOS detector's eyes;
/// iOS keeps its richer scoped-proxy + NetworkExtension
/// evaluation above).
nonisolated enum VpnInterfaceScanV2 {
    static func details() -> [VpnInterfaceDetail] {
        var names: [String] = []
        var addresses: [String: [String]] = [:]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard (current.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  VpnClassificationV2.isTunnel(name) else { continue }
            if !names.contains(name) { names.append(name) }
            guard let addr = current.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6)
            else { continue }
            let length = family == sa_family_t(AF_INET)
                ? socklen_t(MemoryLayout<sockaddr_in>.size)
                : socklen_t(MemoryLayout<sockaddr_in6>.size)
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, length, &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let address = String(cString: buffer)
                if !addresses[name, default: []].contains(address) {
                    addresses[name, default: []].append(address)
                }
            }
        }
        return names.sorted().map { name in
            let addrs = addresses[name] ?? []
            let ipv4 = addrs.first { VpnClassificationV2.isTunnelIPv4($0) }
            let kind = VpnClassificationV2.prefixes.first { name.hasPrefix($0) } ?? "tun"
            return VpnInterfaceDetail(
                name: name, kind: kind, kindLabel: "Tunnel",
                addresses: addrs, seenViaTunnelScan: true,
                seenViaProxySettings: false,
                classification: ipv4 == nil ? .systemTunnel : .managedVpn,
                classificationReason: ipv4.map {
                    "Carries a tunnel-assigned IPv4 address (\($0))"
                } ?? "No tunnel IPv4 address - a system tunnel, or a VPN this check cannot see")
        }
    }
}
