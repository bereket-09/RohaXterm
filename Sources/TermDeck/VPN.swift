import AppKit
import SwiftUI

/// Watches the VPN clients installed on this Mac so TermDeck can show which
/// tunnels are up, and warn when a session's folder says it needs a VPN
/// (MobaXterm-style folder names such as "Cellact  [VPN: FortiClient]").
///
/// Detection per client:
/// - NetworkExtension VPNs (WireGuard, ProtonVPN, FortiClient, …): `scutil --nc list`
/// - Cloudflare WARP: `warp-cli status`
/// - NetBird: `netbird status`
/// - GlobalProtect / SecoClient / others without a CLI: app running + a tunnel
///   interface with an address that no other client claims.
enum VPNState: Equatable {
    case notInstalled, closed, disconnected, connecting, connected, running

    var label: String {
        switch self {
        case .notInstalled: "Not installed"
        case .closed: "App closed"
        case .disconnected: "Disconnected"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .running: "App open"
        }
    }

    var color: Color {
        switch self {
        case .connected: .green
        case .connecting: .yellow
        case .running: .blue
        case .disconnected: .orange
        case .closed, .notInstalled: .gray
        }
    }
}

struct VPNProvider: Identifiable, Hashable {
    let id: String
    let name: String
    /// Apps that are this client (first one is launched by "Open").
    let bundleIDs: [String]
    /// Lower-cased words that identify it in a folder's "[VPN: …]" tag.
    let keywords: [String]
    /// NetworkExtension provider bundle id prefix as shown by `scutil --nc list`.
    var neProvider: String? = nil
    var cli: CLI? = nil

    enum CLI: Hashable { case warp, netbird }

    static let all: [VPNProvider] = [
        VPNProvider(id: "warp", name: "Cloudflare WARP", bundleIDs: ["com.cloudflare.1dot1dot1dot1.macos"],
                    keywords: ["warp", "cloudflare"], cli: .warp),
        VPNProvider(id: "netbird", name: "NetBird", bundleIDs: ["io.netbird.client", "netbird-ui"],
                    keywords: ["netbird"], cli: .netbird),
        VPNProvider(id: "forticlient", name: "FortiClient", bundleIDs: ["com.fortinet.FortiClient"],
                    keywords: ["forti"], neProvider: "com.fortinet"),
        VPNProvider(id: "globalprotect", name: "GlobalProtect", bundleIDs: ["com.paloaltonetworks.GlobalProtect.client"],
                    keywords: ["globalprotect", "global protect", "palo alto"]),
        VPNProvider(id: "wireguard", name: "WireGuard", bundleIDs: ["com.wireguard.macos"],
                    keywords: ["wireguard", "wg"], neProvider: "com.wireguard"),
        VPNProvider(id: "secoclient", name: "SecoClient", bundleIDs: ["work.VPNClient"],
                    keywords: ["seco", "huawei"]),
        VPNProvider(id: "protonvpn", name: "ProtonVPN", bundleIDs: ["ch.protonvpn.mac"],
                    keywords: ["proton"], neProvider: "ch.protonvpn"),
        VPNProvider(id: "cisco", name: "Cisco Secure Client", bundleIDs: ["com.cisco.secureclient.gui", "com.cisco.anyconnect.gui"],
                    keywords: ["cisco", "anyconnect"]),
        VPNProvider(id: "openvpn", name: "OpenVPN Connect", bundleIDs: ["org.openvpn.client.app", "net.tunnelblick.tunnelblick"],
                    keywords: ["openvpn", "tunnelblick"]),
        VPNProvider(id: "ivanti", name: "Ivanti Secure Access", bundleIDs: ["net.pulsesecure.Pulse-Secure", "com.ivanti.secureaccess"],
                    keywords: ["ivanti", "pulse"]),
    ]

    static func matching(tag: String) -> VPNProvider? {
        let t = tag.lowercased()
        return all.first { p in p.keywords.contains { t.range(of: "\\b\($0)", options: .regularExpression) != nil } }
    }
}

struct VPNStatus: Identifiable, Equatable {
    let provider: VPNProvider
    var state: VPNState
    /// IP, profile name or interface.
    var detail: String = ""
    /// For NetworkExtension VPNs: the configuration names (for connect/disconnect).
    var neConfigs: [String] = []
    var id: String { provider.id }
}

@MainActor
final class VPNMonitor: ObservableObject {
    static let shared = VPNMonitor()

    @Published private(set) var statuses: [VPNStatus] = []
    /// The user's own VPN manager app, if installed.
    @Published private(set) var hubURL: URL?
    @Published private(set) var hubRunning = false
    @Published private(set) var busy: Set<String> = []
    /// Connect/disconnect requests still settling: provider id → wanted connected?
    @Published private(set) var pending: [String: Bool] = [:]
    /// Last failure per provider, shown under the row / in the banner.
    @Published private(set) var lastError: [String: String] = [:]
    /// Providers whose app was opened because TermDeck can't switch them itself.
    @Published private(set) var handedOff: Set<String> = []

    func isBusy(_ id: String) -> Bool { busy.contains(id) || pending[id] != nil }

    static let hubBundleID = "com.bereket09.vpnhub"
    private var timer: Timer?
    private var refreshing = false

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    /// Only the clients that are installed, connected ones first.
    var installed: [VPNStatus] {
        statuses.filter { $0.state != .notInstalled }
            .sorted { rank($0.state) < rank($1.state) || (rank($0.state) == rank($1.state) && $0.provider.name < $1.provider.name) }
    }

    var connectedCount: Int { statuses.filter { $0.state == .connected }.count }

    private func rank(_ s: VPNState) -> Int {
        switch s { case .connected: 0; case .connecting: 1; case .running: 2; case .disconnected: 3; case .closed: 4; case .notInstalled: 5 }
    }

    func status(_ id: String) -> VPNStatus? { statuses.first { $0.provider.id == id } }

    // MARK: Folder tags

    /// The VPN a session expects, from the nearest folder named "… [VPN: X]".
    nonisolated static func requiredVPN(for folder: [String]) -> (tag: String, provider: VPNProvider?)? {
        for name in folder.reversed() {
            if let r = name.range(of: #"\[\s*VPN\s*:\s*([^\]]+)\]"#, options: [.regularExpression, .caseInsensitive]) {
                let inner = String(name[r]).replacingOccurrences(of: #"^\[\s*VPN\s*:\s*|\]$"#, with: "", options: [.regularExpression, .caseInsensitive])
                    .trimmingCharacters(in: .whitespaces)
                return (inner, VPNProvider.matching(tag: inner))
            }
        }
        return nil
    }

    // MARK: Refresh

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let runningNames = NSWorkspace.shared.runningApplications.compactMap { $0.executableURL?.lastPathComponent.lowercased() }
        hubURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.hubBundleID)
        hubRunning = running.contains(Self.hubBundleID)

        let installedIDs: [String: Bool] = Dictionary(uniqueKeysWithValues: VPNProvider.all.map { p in
            (p.id, p.bundleIDs.contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
                || (p.id == "netbird" && (FileManager.default.fileExists(atPath: "/Applications/Netbird UI.app") || Self.netbirdPath != nil))
                || (p.id == "warp" && Self.warpPath != nil))
        })

        Task.detached(priority: .utility) {
            let probe = VPNProbe.run()
            await MainActor.run {
                self.apply(probe: probe, running: running, runningNames: runningNames, installedIDs: installedIDs)
                self.refreshing = false
            }
        }
    }

    private func apply(probe: VPNProbe.Result, running: Set<String>, runningNames: [String], installedIDs: [String: Bool]) {
        var out: [VPNStatus] = []
        var claimedIPs = Set<String>()

        for p in VPNProvider.all {
            let appRunning = p.bundleIDs.contains(where: running.contains)
                || (p.id == "netbird" && runningNames.contains { $0.contains("netbird") })
                || (p.id == "globalprotect" && runningNames.contains("pangps"))
            var st = VPNStatus(provider: p, state: installedIDs[p.id] == true ? (appRunning ? .running : .closed) : .notInstalled)

            if let prefix = p.neProvider {
                let configs = probe.ne.filter { $0.provider.hasPrefix(prefix) }
                st.neConfigs = configs.map(\.name)
                if let c = configs.first(where: { $0.state == "Connected" }) {
                    st.state = .connected; st.detail = c.name
                } else if let c = configs.first(where: { $0.state == "Connecting" }) {
                    st.state = .connecting; st.detail = c.name
                } else if !configs.isEmpty, st.state == .notInstalled || st.state == .closed {
                    st.state = .disconnected
                } else if !configs.isEmpty {
                    st.state = appRunning ? .disconnected : .closed
                }
            }
            switch p.cli {
            case .warp?:
                if let w = probe.warp {
                    st.state = w.lowercased().contains("connected") && !w.lowercased().contains("disconnected") ? .connected
                        : w.lowercased().contains("connecting") ? .connecting : (appRunning ? .disconnected : .closed)
                    if st.state == .connected, let ip = probe.ifaces.first(where: { $0.ip.hasPrefix("100.96.") })?.ip {
                        st.detail = ip; claimedIPs.insert(ip)
                    }
                }
            case .netbird?:
                if let n = probe.netbird {
                    if n.management == "Connected" {
                        st.state = .connected
                        st.detail = n.ip ?? ""
                        if let ip = n.ip { claimedIPs.insert(ip) }
                    } else if n.daemon {
                        st.state = .disconnected
                    }
                }
            case nil: break
            }
            out.append(st)
        }

        // Clients without a status API: an unclaimed tunnel address while the app runs.
        let unclaimed = probe.ifaces.filter { !claimedIPs.contains($0.ip) && !$0.ip.hasPrefix("100.96.") }
        for id in ["globalprotect", "secoclient", "cisco", "openvpn", "ivanti"] {
            guard let i = out.firstIndex(where: { $0.provider.id == id }), out[i].state == .running else { continue }
            let preferred = id == "globalprotect" ? probe.ifaces.first { $0.name.hasPrefix("gpd") } : nil
            if let iface = preferred ?? unclaimed.first(where: { !claimedIPs.contains($0.ip) }) {
                out[i].state = .connected
                out[i].detail = "\(iface.ip) · \(iface.name)"
                claimedIPs.insert(iface.ip)
            }
        }
        for st in out where st.state == .connected { handedOff.remove(st.provider.id); lastError[st.provider.id] = nil }
        if out != statuses { statuses = out }
    }

    // MARK: Actions

    /// Opens the client's own app, or the central VPN Hub when it is installed (the Hub manages
    /// every VPN, so its own app is never needed then).
    func openApp(_ p: VPNProvider) {
        if hubURL != nil { openHub(vpn: hubVPN(for: p)); return }
        openClientApp(p)
    }

    /// The name of what "Open" opens for this client.
    func openLabel(_ p: VPNProvider) -> String { hubURL != nil ? "VPN Hub" : p.name }

    func openClientApp(_ p: VPNProvider) {
        if p.id == "netbird", let u = URL(string: "file:///Applications/Netbird%20UI.app") , FileManager.default.fileExists(atPath: u.path) {
            NSWorkspace.shared.open(u); return
        }
        for b in p.bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) {
                NSWorkspace.shared.openApplication(at: url, configuration: .init()); return
            }
        }
    }

    func openHub() {
        if let u = hubURL { NSWorkspace.shared.openApplication(at: u, configuration: .init()) }
    }

    /// Opens VPN Hub on one VPN, or asks it to connect/disconnect that VPN (vpnhub:// links).
    func openHub(vpn id: String?, action: String = "show") {
        guard let id, hubURL != nil, let u = URL(string: "vpnhub://\(action)/\(id)") else { openHub(); return }
        NSWorkspace.shared.open(u)
    }

    /// VPN Hub's id for this client, read from the status file VPN Hub keeps up to date
    /// (~/Library/Application Support/VPN Hub/status.json). Nil when none or several match.
    func hubVPN(for p: VPNProvider) -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VPN Hub/status.json")
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = o["vpns"] as? [[String: Any]] else { return nil }
        let ids = list.compactMap { v -> String? in
            guard let id = v["id"] as? String, let client = v["client"] as? String else { return nil }
            return VPNProvider.matching(tag: client)?.id == p.id ? id : nil
        }
        return ids.count == 1 ? ids[0] : nil
    }

    /// Whether TermDeck can switch this client on/off itself.
    func canToggle(_ s: VPNStatus) -> Bool { !s.neConfigs.isEmpty || s.provider.cli != nil }

    func toggle(_ s: VPNStatus) {
        let connect = s.state != .connected && s.state != .connecting
        var cmd: (String, [String])?
        if let name = s.neConfigs.first {
            cmd = ("/usr/sbin/scutil", ["--nc", connect ? "start" : "stop", name])
        } else if s.provider.cli == .warp, let w = Self.warpPath {
            cmd = (w, ["--accept-tos", connect ? "connect" : "disconnect"])
        } else if s.provider.cli == .netbird, let n = Self.netbirdPath {
            cmd = (n, [connect ? "up" : "down"])
        }
        guard let (exe, args) = cmd else {
            // VPN Hub can drive clients TermDeck can't (GlobalProtect, SecoClient, OpenConnect…).
            if hubURL != nil, let hub = hubVPN(for: s.provider) {
                openHub(vpn: hub, action: connect ? "connect" : "disconnect")
                Activity.log(.admin, connect ? "vpn-connect" : "vpn-disconnect",
                             "Asked VPN Hub to \(connect ? "connect" : "disconnect") \(s.provider.name)", detail: hub, status: .info)
            } else {
                openApp(s.provider)
            }
            handedOff.insert(s.id)
            return
        }
        Activity.log(.admin, connect ? "vpn-connect" : "vpn-disconnect",
                     "\(connect ? "Connecting" : "Disconnecting") \(s.provider.name) from TermDeck", detail: s.neConfigs.first ?? "", status: .info)
        lastError[s.id] = nil
        busy.insert(s.id)
        pending[s.id] = connect
        let id = s.id, name = s.provider.name
        Task.detached {
            let out = VPNProbe.exec(exe, args, timeout: 20)
            let failed: String? = {
                guard let out else { return "\(name) did not respond." }
                let l = out.lowercased()
                if l.contains("error") || l.contains("no service") || l.contains("failed") || l.contains("not permitted") {
                    return out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first
                }
                return nil
            }()
            await MainActor.run { self.busy.remove(id) }
            if let failed {
                await MainActor.run { self.pending[id] = nil; self.lastError[id] = failed; self.refresh() }
                return
            }
            // The command returns before the tunnel is up: poll until it settles.
            let deadline = Date().addingTimeInterval(45)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let done: Bool = await MainActor.run {
                    self.refresh()
                    let st = self.status(id)?.state
                    return connect ? st == .connected : (st != .connected && st != .connecting)
                }
                if done { break }
            }
            await MainActor.run {
                let st = self.status(id)?.state
                let ok = connect ? st == .connected : st != .connected
                if !ok { self.lastError[id] = connect ? "\(name) didn't connect within 45 s. Open \(self.hubURL != nil ? "VPN Hub" : name) to check." : "\(name) is still connected." }
                self.pending[id] = nil
                Activity.log(.admin, connect ? "vpn-connect" : "vpn-disconnect",
                             ok ? "\(name) \(connect ? "connected" : "disconnected")" : (self.lastError[id] ?? ""),
                             detail: "", status: ok ? .ok : .failed)
            }
        }
    }

    nonisolated static var warpPath: String? {
        ["/usr/local/bin/warp-cli", "/opt/homebrew/bin/warp-cli"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    nonisolated static var netbirdPath: String? {
        ["/opt/homebrew/bin/netbird", "/usr/local/bin/netbird"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// Runs the status commands off the main thread.
enum VPNProbe {
    struct NEConfig { let name: String; let provider: String; let state: String }
    struct NetBird { let daemon: Bool; let management: String?; let ip: String? }
    struct Iface { let name: String; let ip: String }
    struct Result { var ne: [NEConfig] = []; var warp: String?; var netbird: NetBird?; var ifaces: [Iface] = [] }

    static func run() -> Result {
        var r = Result()
        // scutil --nc list
        if let out = exec("/usr/sbin/scutil", ["--nc", "list"], timeout: 4) {
            for line in out.split(separator: "\n") {
                let l = String(line)
                guard let st = l.range(of: #"\((\w+)\)"#, options: .regularExpression),
                      let nm = l.range(of: #""[^"]+""#, options: .regularExpression),
                      let pv = l.range(of: #"\[VPN:([^\]]+)\]"#, options: .regularExpression) else { continue }
                r.ne.append(NEConfig(name: String(l[nm]).trimmingCharacters(in: CharacterSet(charactersIn: "\"")),
                                     provider: String(l[pv]).replacingOccurrences(of: "[VPN:", with: "").replacingOccurrences(of: "]", with: ""),
                                     state: String(l[st]).trimmingCharacters(in: CharacterSet(charactersIn: "()"))))
            }
        }
        if let w = VPNMonitor.warpPath, let out = exec(w, ["--accept-tos", "status"], timeout: 4) {
            r.warp = out.split(separator: "\n").first { $0.contains("Status") }.map(String.init) ?? out
        }
        if let n = VPNMonitor.netbirdPath, let out = exec(n, ["status"], timeout: 4) {
            let mgmt = out.split(separator: "\n").first { $0.hasPrefix("Management:") }
                .map { $0.replacingOccurrences(of: "Management:", with: "").trimmingCharacters(in: .whitespaces) }
            let ip = out.split(separator: "\n").first { $0.hasPrefix("NetBird IP:") }
                .map { $0.replacingOccurrences(of: "NetBird IP:", with: "").trimmingCharacters(in: .whitespaces) }
                .map { String($0.split(separator: "/").first ?? "") }
            r.netbird = NetBird(daemon: !out.lowercased().contains("daemon is not running"), management: mgmt.map { String($0.split(separator: " ").first ?? "") }, ip: ip)
        }
        r.ifaces = tunnelInterfaces()
        return r
    }

    /// IPv4 addresses on utun/ppp/ipsec/gpd/tun interfaces.
    static func tunnelInterfaces() -> [Iface] {
        var out: [Iface] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let name = String(cString: cur.pointee.ifa_name)
            guard ["utun", "ppp", "ipsec", "gpd", "tun", "tap", "wg"].contains(where: name.hasPrefix),
                  let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(Iface(name: name, ip: String(cString: host)))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    @discardableResult
    static func exec(_ exe: String, _ args: [String], timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        let data = LockedData()
        let reader = Thread {
            while true {
                let d = pipe.fileHandleForReading.availableData
                if d.isEmpty { break }
                data.append(d)
            }
        }
        reader.start()
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); return nil }
        Thread.sleep(forTimeInterval: 0.05)
        return String(decoding: data.value, as: UTF8.self)
    }
}

// MARK: - Toolbar indicator

struct VPNToolbarButton: View {
    @ObservedObject var window: WindowModel
    @ObservedObject var vpn = VPNMonitor.shared

    var body: some View {
        Button { window.showVPNPanel.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: vpn.connectedCount > 0 ? "lock.shield.fill" : "lock.shield")
                    .foregroundStyle(vpn.connectedCount > 0 ? Color.green : .secondary)
                if vpn.connectedCount > 0 {
                    Text("\(vpn.connectedCount)").font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
            }
        }
        .help(vpn.connectedCount > 0
              ? "VPN: " + vpn.installed.filter { $0.state == .connected }.map(\.provider.name).joined(separator: ", ")
              : "No VPN connected")
        .popover(isPresented: $window.showVPNPanel, arrowEdge: .bottom) { VPNPanel() }
    }
}

struct VPNPanel: View {
    @ObservedObject var vpn = VPNMonitor.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("VPN CONNECTIONS").font(.system(size: 10.5, weight: .bold)).kerning(0.6).foregroundStyle(.secondary)
                Spacer()
                Button { vpn.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(HoverButtonStyle()).help("Refresh").accessibilityLabel("Refresh")
            }
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)

            if vpn.hubURL != nil {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.3.group").frame(width: 22)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("VPN Hub").font(.system(size: 12.5, weight: .semibold))
                        Text(vpn.hubRunning ? "Running" : "Not running").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(vpn.hubRunning ? "Show" : "Open") { vpn.openHub() }.controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
                Divider()
            }

            ForEach(vpn.installed) { s in VPNRow(status: s) }
            if vpn.installed.isEmpty {
                Text("No VPN clients found.").font(.callout).foregroundStyle(.secondary).padding(12)
            }

            Text("Folders named “… [VPN: FortiClient]” warn you when that VPN is off.")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                .padding(12)
        }
        .frame(width: 340)
    }
}

struct VPNRow: View {
    let status: VPNStatus
    @ObservedObject var vpn = VPNMonitor.shared
    @State private var hover = false

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(status.state.color).frame(width: 8, height: 8)
                .shadow(color: status.state == .connected ? .green.opacity(0.7) : .clear, radius: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.provider.name).font(.system(size: 12.5))
                if let err = vpn.lastError[status.id] {
                    Text(err).font(.system(size: 10.5)).foregroundStyle(.red).lineLimit(2).help(err)
                } else if let want = vpn.pending[status.id] {
                    Text(want ? "Connecting…" : "Disconnecting…").font(.system(size: 10.5)).foregroundStyle(.orange)
                } else if vpn.handedOff.contains(status.id) && status.state != .connected {
                    Text("Opened \(status.provider.name) — connect there").font(.system(size: 10.5)).foregroundStyle(.secondary)
                } else {
                    Text(status.detail.isEmpty ? status.state.label : "\(status.state.label) · \(status.detail)")
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if vpn.isBusy(status.id) {
                ProgressView().controlSize(.small)
            } else if vpn.canToggle(status) {
                Toggle("", isOn: Binding(get: { status.state == .connected || status.state == .connecting },
                                         set: { _ in vpn.toggle(status) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .help(status.state == .connected ? "Disconnect" : "Connect")
            }
            if vpn.hubURL == nil {
                Button { vpn.openApp(status.provider) } label: { Image(systemName: "arrow.up.forward.app") }
                    .buttonStyle(HoverButtonStyle()).help("Open \(vpn.openLabel(status.provider))").accessibilityLabel("Open \(vpn.openLabel(status.provider))")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
    }
}

/// Shown on a tab whose folder asks for a VPN that is not connected.
struct VPNWarningBanner: View {
    @ObservedObject var tab: TabItem
    @ObservedObject var vpn = VPNMonitor.shared
    @State private var dismissed = false
    /// Set when the user pressed Connect here, so the session retries once the VPN is up.
    @State private var retryWhenUp = false

    var body: some View {
        if !dismissed, let req = VPNMonitor.requiredVPN(for: tab.session.folder) {
            let st = req.provider.flatMap { vpn.status($0.id) }
            let busy = st.map { vpn.isBusy($0.id) } ?? false
            if st?.state != .connected || retryWhenUp {
                Banner(icon: busy ? "lock.shield" : (st?.state == .connected ? "checkmark.shield.fill" : "lock.shield"),
                       text: message(req.tag, st, busy: busy),
                       tint: st.flatMap { vpn.lastError[$0.id] } != nil ? .red : (st?.state == .connected ? .green : .orange)) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else if let st, st.state != .connected, vpn.canToggle(st) {
                        Button(vpn.lastError[st.id] != nil ? "Try Again" : "Connect") {
                            retryWhenUp = true
                            vpn.toggle(st)
                        }.buttonStyle(.borderedProminent)
                    }
                    Button("VPN Connections…") {
                        tab.window?.showVPNPanel = true
                        retryWhenUp = true
                    }
                    .help("Open the VPN menu under the shield in the header")
                    if case .ended = tab.status, !busy {
                        Button("Retry") { retryWhenUp = false; tab.reconnect() }
                    }
                    Button { dismissed = true } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .animation(.easeInOut(duration: 0.2), value: busy)
                .onChange(of: st?.state) { _, new in
                    guard new == .connected, retryWhenUp else { return }
                    // VPN came up after the user asked for it here: reconnect a session that failed meanwhile.
                    if case .ended = tab.status { tab.reconnect() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { retryWhenUp = false }
                }
            }
        }
    }

    private func message(_ tag: String, _ st: VPNStatus?, busy: Bool) -> String {
        guard let st else { return "This folder expects VPN “\(tag)”" }
        if let err = vpn.lastError[st.id] { return err }
        if busy { return vpn.pending[st.id] == false ? "Disconnecting \(st.provider.name)…" : "Connecting \(st.provider.name)…" }
        if st.state == .connected { return "\(st.provider.name) connected" + (tabEnded ? " — reconnecting…" : "") }
        if vpn.handedOff.contains(st.id) || retryWhenUp { return "Waiting for \(st.provider.name) to connect…" }
        return "Needs \(st.provider.name) — \(st.state.label.lowercased())"
    }
    private var tabEnded: Bool { if case .ended = tab.status { return true }; return false }
}

/// Small shield next to folders that carry a "[VPN: …]" tag.
struct FolderVPNBadge: View {
    let path: [String]
    @ObservedObject var vpn = VPNMonitor.shared

    var body: some View {
        if path.count == 1, let req = VPNMonitor.requiredVPN(for: path) {
            let st = req.provider.flatMap { vpn.status($0.id) }
            Image(systemName: st?.state == .connected ? "lock.shield.fill" : "lock.shield")
                .font(.system(size: 10))
                .foregroundStyle(st?.state == .connected ? Color.green : Color.secondary.opacity(0.6))
                .help("\(req.tag): \(st?.state.label ?? "unknown client")")
                .accessibilityLabel("\(req.tag): \(st?.state.label ?? "unknown client")")
        }
    }
}
