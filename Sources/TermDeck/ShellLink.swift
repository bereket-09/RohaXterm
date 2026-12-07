import Darwin
import Foundation
import SwiftUI

/// Notices `ssh` typed inside a Local shell tab and finds the saved session it reaches,
/// so the Docker / Telecom / Kubernetes / AWS panels can read that server through the saved
/// session's own background connection.
enum ShellLink {
    /// Arguments of a running process (sysctl KERN_PROCARGS2; no subprocess).
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }      // exec path
        while i < size, buf[i] == 0 { i += 1 }      // padding
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    struct Target: Equatable {
        var destination: String   // as typed: alias, host or user@host
        var user: String?
        var port: Int?
        var configFile: String?
    }

    /// Parses an ssh command line; nil if it is not an interactive login to one host.
    static func parse(_ argv: [String]) -> Target? {
        guard let exe = argv.first, (exe as NSString).lastPathComponent == "ssh" else { return nil }
        let withValue = Set("BbcDEeFIiJLlmOoPpQRSWw")
        var t = Target(destination: "")
        var i = 1
        while i < argv.count {
            let a = argv[i]
            if a == "--" { i += 1; break }
            guard a.hasPrefix("-"), a.count > 1 else { break }
            let flags = Array(a.dropFirst())
            var j = 0
            while j < flags.count {
                let f = flags[j]
                if withValue.contains(f) {
                    let rest = String(flags[(j + 1)...])
                    let value: String
                    if !rest.isEmpty { value = rest } else { i += 1; value = i < argv.count ? argv[i] : "" }
                    switch f {
                    case "p": t.port = Int(value)
                    case "l": t.user = value
                    case "F": t.configFile = value
                    case "O", "W": return nil          // control / stdio forwarding, not a login
                    default: break
                    }
                    break
                }
                if f == "N" || f == "f" || f == "V" || f == "G" { return nil }
                j += 1
            }
            i += 1
        }
        guard i < argv.count else { return nil }
        t.destination = argv[i]
        if t.destination.hasPrefix("ssh://") {
            var d = String(t.destination.dropFirst(6))
            if let c = d.lastIndex(of: ":"), let p = Int(d[d.index(after: c)...]) { t.port = p; d = String(d[..<c]) }
            t.destination = d
        }
        if let at = t.destination.lastIndex(of: "@") {
            if t.user == nil { t.user = String(t.destination[..<at]) }
        }
        return t.destination.isEmpty ? nil : t
    }

    struct Resolved: Equatable { var alias: String; var hostname: String; var user: String; var port: Int }

    /// What ssh itself would connect to (`ssh -G` applies ~/.ssh/config).
    static func resolve(_ t: Target) async -> Resolved {
        var args = ["-G"]
        if let f = t.configFile { args += ["-F", f] }
        if let p = t.port { args += ["-p", String(p)] }
        if let u = t.user { args += ["-l", u] }
        args += ["--", t.destination]
        let out = await LocalRun.run(SSHCommand.ssh, args, timeout: 5) ?? ""
        var r = Resolved(alias: hostPart(t.destination), hostname: hostPart(t.destination), user: t.user ?? "", port: t.port ?? 22)
        for line in out.split(separator: "\n") {
            let kv = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "hostname": r.hostname = kv[1]
            case "user": r.user = kv[1]
            case "port": r.port = Int(kv[1]) ?? r.port
            default: break
            }
        }
        return r
    }

    static func hostPart(_ d: String) -> String {
        if let at = d.lastIndex(of: "@") { return String(d[d.index(after: at)...]) }
        return d
    }

    /// The saved SSH session that reaches the same host (and, preferably, the same user).
    static func match(_ r: Resolved, in sessions: [Session]) -> Session? {
        let host = r.hostname.lowercased(), alias = r.alias.lowercased()
        func score(_ s: Session) -> Int {
            guard s.kind == .ssh else { return 0 }
            let h = s.host.lowercased()
            var v = 0
            if h == host || h == alias { v = 100 }
            else if !alias.isEmpty, alias.count >= 4, s.name.lowercased().contains(alias) { v = 40 }
            else if host.count >= 7, s.name.lowercased().contains(host) { v = 40 }
            guard v > 0 else { return 0 }
            if s.port == r.port { v += 10 }
            if !r.user.isEmpty, s.username == r.user { v += 20 } else if !s.username.isEmpty, s.username != r.user { v -= 15 }
            if s.jumpHost.isEmpty { v += 1 }
            return v
        }
        return sessions.map { ($0, score($0)) }.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    /// Background logins only happen without bothering the user: a saved password or a key.
    static func canConnectQuietly(_ s: Session) -> Bool {
        !s.keyPath.isEmpty || Vault.password(for: s.vaultAccount) != nil
    }
}

/// Bar above the server panels of a Local shell tab that is running ssh.
struct ShellLinkBar: View {
    @ObservedObject var tab: TabItem
    @ObservedObject var window: WindowModel

    var body: some View {
        if tab.session.kind == .local, let target = tab.shellSSHTarget {
            HStack(spacing: 8) {
                Image(systemName: tab.linkState == .up ? "link" : "link.badge.plus").font(.system(size: 11))
                    .foregroundStyle(tab.linkState == .up ? Color.green : tab.linkState == .failed ? .orange : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    if let s = tab.linkedSession {
                        Text(s.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                        Text(statusText).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                    } else {
                        Text("ssh \(target)").font(.system(size: 11, weight: .semibold, design: .monospaced)).lineLimit(1)
                        Text("Not a saved session, so RohaXterm can't read it.").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if let s = tab.linkedSession {
                    if tab.linkState == .idle || tab.linkState == .failed {
                        Button("Connect") { tab.connectLink() }.controlSize(.small)
                            .help("Log in to \(s.name) in the background so the panels can read it")
                    }
                    Button("Open Tab") { window.open(s) }.controlSize(.small)
                        .help("Open \(s.name) as its own SSH tab")
                } else if let q = SSHCommand.quickSession(target) {
                    Button("Open as SSH Tab") { window.open(q) }.controlSize(.small)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.07))
            .overlay(alignment: .bottom) { Rectangle().fill(DS.hairline).frame(height: 1) }
        }
    }

    private var statusText: String {
        switch tab.linkState {
        case .up: "Read in the background through this saved session"
        case .connecting: "Connecting in the background…"
        case .failed: tab.linkError ?? "Background login failed"
        case .idle: "Saved session for this ssh — connect to read its panels"
        }
    }
}
