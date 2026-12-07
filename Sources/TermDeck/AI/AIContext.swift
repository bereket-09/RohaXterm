import Foundation
import SwiftUI

// MARK: - Context chips

/// One explicit, user-visible, removable piece of context attached to the next message.
struct ContextItem: Identifiable, Equatable {
    enum Kind: String { case tab, selection, lines, docker, telecom, remote, file }
    let id = UUID()
    var kind: Kind
    var title: String
    var detail: String = ""
    var body: String
    /// Set when the source was cut to fit a cap. Always surfaced to the user and to the model.
    var truncationNote: String?
    /// Captured automatically (live screen / Docker); refreshed on every question.
    var auto = false

    var icon: String {
        switch kind {
        case .tab: "server.rack"
        case .selection: "text.cursor"
        case .lines: "list.bullet.rectangle"
        case .docker: DockerWhale.symbolName
        case .telecom: "antenna.radiowaves.left.and.right"
        case .remote: "doc.text.magnifyingglass"
        case .file: "doc.text"
        }
    }
    var sizeLabel: String { Self.fmtBytes(body.utf8.count) }

    static func fmtBytes(_ n: Int) -> String {
        n < 1024 ? "\(n) B" : n < 1024 * 1024 ? String(format: "%.1f KB", Double(n) / 1024) : String(format: "%.1f MB", Double(n) / 1_048_576)
    }
}

// MARK: - Gathering context from a tab

@MainActor
enum AIContextBuilder {
    static let selectionCap = 30_000
    static let linesCap = 60_000

    static func customer(of s: Session) -> String {
        guard let first = s.folder.first else { return "" }
        return FolderLabel.clean(first)
    }

    static func knownHosts(_ tab: TabItem?) -> [String] {
        guard let s = tab?.session else { return [] }
        return [s.host, s.jumpHost, tab?.stats?.stats?.hostname ?? ""].filter { !$0.isEmpty }
    }

    static func fmtUptime(_ t: TimeInterval) -> String {
        let d = Int(t) / 86400, h = Int(t) % 86400 / 3600, m = Int(t) % 3600 / 60
        return d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    static func tabInfo(_ tab: TabItem) -> ContextItem {
        let s = tab.session
        var l: [String] = []
        l.append("Session: \(s.name.isEmpty ? s.subtitle : s.name)")
        let cust = customer(of: s)
        if !cust.isEmpty { l.append("Customer: \(cust)") }
        if s.folder.count > 1 { l.append("Folder: \(s.folder.map(FolderLabel.clean).joined(separator: " / "))") }
        if s.kind != .local {
            l.append("Host: \(s.host)  Port: \(s.port)")
            if !s.username.isEmpty { l.append("User: \(s.username)") }
        }
        l.append("Protocol: \(s.kind.label)")
        if !s.jumpHost.isEmpty { l.append("Via jump host: \(s.jumpHost)") }
        if let d = tab.remoteDirectory { l.append("Current directory: \(d)") }
        if let st = tab.stats?.stats {
            if !st.os.isEmpty { l.append("OS: \(st.os)") }
            if let u = st.uptime { l.append("Uptime: \(fmtUptime(u))") }
            if let c = st.cpuPercent { l.append("CPU: \(Int(c))%" + (st.cores.map { " of \($0) cores" } ?? "")) }
            if let ld = st.load { l.append(String(format: "Load: %.2f %.2f %.2f", ld.0, ld.1, ld.2)) }
            if let u = st.memUsed, let t = st.memTotal, t > 0 { l.append("Memory: \(ContextItem.fmtBytes(Int(u))) of \(ContextItem.fmtBytes(Int(t))) (\(Int(u / t * 100))%)") }
            if let p = st.diskPercent { l.append("Disk (/): \(Int(p))%") }
        }
        return ContextItem(kind: .tab, title: "Tab: \(s.name.isEmpty ? s.subtitle : s.name)", detail: s.subtitle, body: l.joined(separator: "\n"))
    }

    static func selection(_ tab: TabItem) -> ContextItem? {
        guard let sel = tab.terminal?.getSelection(), !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return selectionItem(sel)
    }

    static func selectionItem(_ text: String) -> ContextItem {
        var t = text
        var note: String?
        if t.count > selectionCap {
            t = String(t.suffix(selectionCap))
            note = "Selection truncated to its last \(selectionCap / 1000) KB (it was \(text.count / 1000) KB)."
        }
        let lines = t.split(separator: "\n", omittingEmptySubsequences: false).count
        return ContextItem(kind: .selection, title: "Selection", detail: "\(lines) line\(lines == 1 ? "" : "s")", body: t, truncationNote: note)
    }

    static func lastLines(_ tab: TabItem, count: Int) -> ContextItem? {
        guard tab.hasTerminal else { return nil }
        let all = tab.allText()
        var lines = all.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        guard !lines.isEmpty else { return nil }
        var tail = Array(lines.suffix(count))
        var note: String?
        if lines.count > count { note = "Only the last \(count) of \(lines.count) terminal lines are included." }
        var text = tail.joined(separator: "\n")
        if text.count > linesCap {
            text = String(text.suffix(linesCap))
            tail = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            note = "Terminal output was cut to its last \(linesCap / 1000) KB."
        }
        return ContextItem(kind: .lines, title: "Last \(tail.count) lines", detail: "terminal", body: text, truncationNote: note)
    }

    /// Detected products (see products.json), their modules and the live SCTP / Diameter / SMPP picture.
    static func telecom(_ tab: TabItem) -> ContextItem? {
        guard let t = tab.telecom, !t.isEmpty else { return nil }
        var out: [String] = []
        if !t.products.isEmpty {
            out.append("Products detected on this server (from install folders, systemd units, Docker images and Java processes):")
            for p in t.products {
                let mods = p.components.map { c in
                    "\(c.name) \(c.state == .running ? "running" : c.state == .failed ? "DOWN" : "installed, not running")"
                        + (c.ports.isEmpty ? "" : " (:" + c.ports.map(String.init).joined(separator: ", :") + ")")
                        + (c.via.isEmpty ? "" : " [\(c.via.joined(separator: ", "))]")
                }
                out.append("- \(p.name)\(p.version.map { " \($0)" } ?? ""): " + mods.joined(separator: "; "))
            }
            let notes = t.products.compactMap { ProductCatalog.current.product(id: $0.id)?.notes }
            if !notes.isEmpty { out.append("\nProduct notes:"); out += notes.map { "- " + $0 } }
        }
        if !t.assocs.isEmpty {
            out.append("\nSCTP associations (\(t.sctpUp)/\(t.assocs.count) up):")
            for a in t.assocs.prefix(30) {
                out.append("- \(a.proto) :\(a.localPort) <-> \(a.peer):\(a.remotePort) \(a.stateName)"
                           + (a.pathsDown > 0 ? ", \(a.pathsDown) of \(a.remoteAddrs.count) paths down" : "")
                           + (a.rtx.map { ", rtx \($0)" } ?? "") + (a.owner.map { ", \($0)" } ?? ""))
            }
        }
        let groups = t.groups.filter { !$0.links.isEmpty }
        if !groups.isEmpty {
            out.append("\nTCP/UDP links by protocol:")
            for g in groups.prefix(30) {
                let bad = g.links.filter { $0.isProblem || $0.isWarning }.prefix(5)
                    .map { "\($0.peer):\($0.peerPort.map(String.init) ?? "*") \($0.state)\($0.sendQ > 0 ? " sendQ=\($0.sendQ)" : "")" }
                out.append("- \(g.title) \(g.subtitle): \(g.up)/\(g.total) established, \(g.peerCount) peers"
                           + (g.listening ? ", listening" : "") + (bad.isEmpty ? "" : "; problems: " + bad.joined(separator: ", ")))
            }
        }
        let rising = t.counterDeltas.filter { $0.key != "SctpCurrEstab" }.sorted { $0.key < $1.key }
        if !rising.isEmpty { out.append("\nSCTP counters rising since the last check: " + rising.map { "\($0.key) +\($0.value)" }.joined(separator: ", ")) }
        let detail = t.products.isEmpty ? "\(t.assocs.count + t.linkCount) links" : t.products.filter { !$0.isInfra }.map(\.name).joined(separator: ", ")
        return ContextItem(kind: .telecom, title: "Telecom & products", detail: detail, body: out.joined(separator: "\n"))
    }

    static func docker(_ tab: TabItem) -> ContextItem? {
        guard let cs = tab.docker?.containers, !cs.isEmpty else { return nil }
        let rows = cs.map { c -> String in
            "\(c.name) | \(c.image) | state=\(c.state) | \(c.status)" + (c.health.map { " | health=\($0)" } ?? "")
                + (c.project.map { " | compose=\($0)" } ?? "")
        }
        return ContextItem(kind: .docker, title: "Docker containers", detail: "\(cs.count)", body: "name | image | state | status\n" + rows.joined(separator: "\n"))
    }
}

// MARK: - Read-only remote fetch

enum RemoteSource: String, CaseIterable, Identifiable {
    case journal, syslog, dockerLogs, nginxError, nginxAccess, dmesg, authLog, file
    var id: String { rawValue }

    var title: String {
        switch self {
        case .journal: "journalctl -u <unit>"
        case .syslog: "/var/log/syslog (or messages)"
        case .dockerLogs: "docker logs <container>"
        case .nginxError: "nginx error log"
        case .nginxAccess: "nginx access log"
        case .dmesg: "dmesg (kernel)"
        case .authLog: "auth / secure log"
        case .file: "File path…"
        }
    }
    var paramLabel: String? {
        switch self {
        case .journal: "Unit"
        case .dockerLogs: "Container"
        case .file: "Path"
        default: nil
        }
    }
    var paramPlaceholder: String {
        switch self {
        case .journal: "nginx.service"
        case .dockerLogs: "container name"
        case .file: "/var/log/app/error.log"
        default: ""
        }
    }

    static let byteCap = 200 * 1024

    static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The read-only command shown to the user (and wrapped into the script).
    func command(param: String, lines: Int, sudoDocker: Bool) -> String? {
        let p = param.trimmingCharacters(in: .whitespaces)
        func ok(_ pattern: String) -> Bool { p.range(of: pattern, options: .regularExpression) != nil }
        switch self {
        case .journal:
            guard ok(#"^[A-Za-z0-9_.@:*\-]+$"#) else { return nil }
            return "journalctl -u \(Self.shq(p)) -n \(lines) --no-pager"
        case .syslog:
            return "f=/var/log/syslog; [ -r \"$f\" ] || f=/var/log/messages; tail -n \(lines) \"$f\""
        case .dockerLogs:
            guard ok(#"^[A-Za-z0-9_.\-/]+$"#) else { return nil }
            return "\(sudoDocker ? "sudo -n " : "")docker logs --tail \(lines) \(Self.shq(p))"
        case .nginxError: return "tail -n \(lines) /var/log/nginx/error.log"
        case .nginxAccess: return "tail -n \(lines) /var/log/nginx/access.log"
        case .dmesg: return "dmesg 2>&1 | tail -n \(lines)"
        case .authLog: return "f=/var/log/auth.log; [ -r \"$f\" ] || f=/var/log/secure; tail -n \(lines) \"$f\""
        case .file:
            guard !p.isEmpty, !p.contains("\n"), !p.contains("\0") else { return nil }
            return "tail -n \(lines) -- \(Self.shq(p))"
        }
    }

    /// Output is capped on the server (last cap+1 bytes) so oversized logs never travel over SSH.
    static func script(for command: String) -> String {
        "( \(command) ) 2>&1 | tail -c \(byteCap + 1)"
    }
}

struct RemoteFetchResult {
    var text: String
    var truncated: Bool
    var command: String
}

@MainActor
enum RemoteFetcher {
    static func fetch(_ src: RemoteSource, param: String, lines: Int, tab: TabItem) async throws -> RemoteFetchResult {
        guard tab.session.kind == .ssh, tab.status == .connected else { throw AIError.notConnected }
        guard let cmd = src.command(param: param, lines: lines, sudoDocker: tab.docker?.usesSudo ?? false) else {
            throw AIError.remote("Invalid \(src.paramLabel?.lowercased() ?? "value"). Use plain names or an absolute path.")
        }
        guard let out = await RemoteExec.run(tab.session, script: RemoteSource.script(for: cmd), timeout: 30) else {
            throw AIError.notConnected
        }
        var data = Data(out.out.utf8)
        var truncated = false
        if data.count > RemoteSource.byteCap {
            truncated = true
            data = data.suffix(RemoteSource.byteCap)
        }
        var text = String(decoding: data, as: UTF8.self)
        if truncated, let nl = text.firstIndex(of: "\n") { text = String(text[text.index(after: nl)...]) }
        return RemoteFetchResult(text: text, truncated: truncated, command: cmd)
    }

    static func item(_ r: RemoteFetchResult, title: String) -> ContextItem {
        ContextItem(kind: .remote, title: title, detail: r.command, body: r.text,
                    truncationNote: r.truncated ? "Output exceeded \(RemoteSource.byteCap / 1024) KB: only the LAST \(RemoteSource.byteCap / 1024) KB is included." : nil)
    }
}

// MARK: - Chunking for map/reduce

enum LogChunker {
    /// Splits on line boundaries into pieces of at most `size` characters.
    static func chunks(_ text: String, size: Int) -> [String] {
        guard text.count > size else { return [text] }
        var out: [String] = []
        var cur = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if cur.count + line.count + 1 > size, !cur.isEmpty { out.append(cur); cur = "" }
            if line.count > size {
                var rest = Substring(line)
                while rest.count > size { out.append(String(rest.prefix(size))); rest = rest.dropFirst(size) }
                cur = String(rest) + "\n"
            } else {
                cur += line + "\n"
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

// MARK: - Terminal injection

enum TerminalInjector {
    /// Text to type for a command. `execute` adds the return key. Multi-line blocks use bracketed paste when
    /// the terminal supports it so that newlines are not run until the user presses return.
    /// Escape sequences, Ctrl keys, CR and invisible/bidi characters. AI text containing any of
    /// these is refused: they could end bracketed paste early, press Return, or hide part of a command.
    static func hasControlCharacters(_ s: String) -> Bool {
        s.unicodeScalars.contains { sc in
            (sc.value < 0x20 && sc != "\n" && sc != "\t") || (0x7F...0x9F).contains(sc.value) || (0x200B...0x200F).contains(sc.value)
                || (0x202A...0x202E).contains(sc.value) || (0x2066...0x2069).contains(sc.value) || sc.value == 0xFEFF
        }
    }

    static func payload(_ command: String, bracketed: Bool, execute: Bool) -> String? {
        if hasControlCharacters(command) { return nil }
        let multi = command.contains("\n")
        if !multi { return execute ? command + "\r" : command }
        if bracketed { return "\u{1b}[200~" + command + "\u{1b}[201~" + (execute ? "\r" : "") }
        return execute ? command.replacingOccurrences(of: "\n", with: "\r") + "\r" : nil
    }
}
