import Foundation

/// Builds OpenSSH command lines for a session.
///
/// TermDeck drives the system `/usr/bin/ssh` and `/usr/bin/sftp` instead of a
/// custom SSH stack, so keys, agents, ~/.ssh/config, known_hosts and every
/// cipher OpenSSH supports work exactly as they do in Terminal. Every
/// connection opens a ControlMaster socket; the SFTP browser and extra tabs
/// for the same host ride on it without logging in again.
enum SSHCommand {
    static let ssh = "/usr/bin/ssh"
    static let sftp = "/usr/bin/sftp"

    static var controlDir: String {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TermDeck/cm", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.path
    }

    static var controlPath: String { controlDir + "/%C" }

    /// App-wide keepalive interval in seconds (Settings → Connection). 0 = off.
    static var defaultKeepAlive: Int {
        UserDefaults.standard.object(forKey: "keepAlive") == nil ? 30 : UserDefaults.standard.integer(forKey: "keepAlive")
    }

    /// Options shared by ssh and sftp, so both hash to the same control socket.
    static func commonOptions(_ s: Session) -> [String] {
        let ka = s.keepAlive >= 0 ? s.keepAlive : defaultKeepAlive
        var o: [String] = [
            "-o", "ControlPath=\(controlPath)",
            "-o", "ServerAliveInterval=\(ka)",
            "-o", "ServerAliveCountMax=\(max(3, UserDefaults.standard.integer(forKey: "keepAliveCount")))",
            "-o", "TCPKeepAlive=yes",
        ]
        if !s.keyPath.isEmpty { o += ["-i", expand(s.keyPath)] }
        if !s.username.isEmpty { o += ["-o", "User=\(s.username)"] }
        if !s.jumpHost.isEmpty { o += ["-o", "ProxyCommand=\(proxyCommand(s))"] }
        return o
    }

    static func proxyCommand(_ s: Session) -> String {
        var parts = [ssh, "-W", "%h:%p", "-p", String(s.jumpPort)]
        if !s.jumpKeyPath.isEmpty { parts += ["-i", shellQuote(expand(s.jumpKeyPath))] }
        if !s.jumpUser.isEmpty { parts += ["-l", shellQuote(s.jumpUser)] }
        parts += ["--", shellQuote(s.jumpHost)]
        return parts.joined(separator: " ")
    }

    /// Arguments for an interactive terminal session.
    static func terminalArgs(_ s: Session) -> [String] {
        var a = commonOptions(s)
        a += ["-o", "ControlMaster=auto", "-o", "ControlPersist=120", "-p", String(s.port)]
        if s.x11Forwarding { a.append("-Y") }
        if s.agentForwarding { a.append("-A") }
        if s.compression { a.append("-C") }
        a += splitArgs(s.extraArgs)
        if !s.startupCommand.isEmpty { a.append("-t") }
        a += ["--", s.host]
        if !s.startupCommand.isEmpty { a.append(s.startupCommand) }
        return a
    }

    /// Arguments that open a background master connection (used when the
    /// file browser needs a connection and no terminal is open).
    static func masterArgs(_ s: Session) -> [String] {
        commonOptions(s) + ["-o", "ControlMaster=yes", "-o", "ControlPersist=600", "-f", "-N", "-p", String(s.port), "--", s.host]
    }

    static func checkArgs(_ s: Session) -> [String] {
        commonOptions(s) + ["-O", "check", "-p", String(s.port), "--", s.host]
    }

    /// True when the session's extra options could point the connection at a different machine
    /// than the one its saved password belongs to.
    static func redirectsHost(_ s: Session) -> Bool {
        let t = (s.extraArgs + " " + s.startupCommand).lowercased()
        return ["hostname", "proxycommand", "proxyjump", "localcommand", "-j ", "-oj", "-w "].contains { t.contains($0) } || t.hasPrefix("-j")
    }

    /// Runs a command over the existing master connection and never logs in. Without a master,
    /// `ControlMaster=no` alone makes ssh connect directly, so background polls would try a real
    /// login every few seconds (and can lock accounts). `ProxyCommand=false` comes first because
    /// ssh keeps the first value given; it does not change the control socket path, so a live
    /// master is still used, and with no master ssh fails at once without opening a connection.
    static func muxExecArgs(_ s: Session, remote: [String] = ["sh", "-s"]) -> [String] {
        ["-o", "ProxyCommand=false"] + commonOptions(s) + ["-o", "ControlMaster=no", "-o", "BatchMode=yes", "-T", "-p", String(s.port), "--", s.host] + remote
    }

    /// A standalone tunnel connection.
    static func tunnelArgs(_ s: Session, _ t: Tunnel) -> [String] {
        var a = ["-o", "ControlPath=none", "-o", "ExitOnForwardFailure=yes"] + stripControl(commonOptions(s))
        switch t.kind {
        case .local: a += ["-L", "\(t.listenPort):\(t.destHost):\(t.destPort)"]
        case .remote: a += ["-R", "\(t.listenPort):\(t.destHost):\(t.destPort)"]
        case .dynamic: a += ["-D", "\(t.listenPort)"]
        }
        return a + ["-N", "-p", String(s.port), "--", s.host]
    }

    private static func stripControl(_ o: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < o.count {
            if o[i] == "-o", i + 1 < o.count, o[i + 1].hasPrefix("ControlPath=") { i += 2; continue }
            out.append(o[i]); i += 1
        }
        return out
    }

    static func sftpArgs(_ s: Session) -> [String] {
        commonOptions(s) + ["-o", "ControlMaster=no", "-P", String(s.port), "-q", "-b", "-", "--", s.host]
    }

    /// Environment for ssh/sftp. Password prompts go through TermDeck's askpass
    /// helper, which can only get answers from the running app's broker with
    /// this connection's token (see AskPassBroker).
    /// Environment for commands that only ride an existing master (BatchMode):
    /// no askpass, no token.
    static func muxEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("TERMDECK_") { env.removeValue(forKey: k) }
        env.removeValue(forKey: "SSH_ASKPASS")
        return env
    }

    static func environment(for s: Session) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("TERMDECK_") { env.removeValue(forKey: k) }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["SSH_ASKPASS"] = Bundle.main.executablePath ?? CommandLine.arguments[0]
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["DISPLAY"] = env["DISPLAY"] ?? ":0"
        env["TERMDECK_ASKPASS"] = "1"
        env["TERMDECK_ASKPASS_SOCKET"] = AskPassBroker.shared.socketPath
        env["TERMDECK_ASKPASS_TOKEN"] = AskPassBroker.shared.issue(for: s)
        return env
    }

    static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

    static func shellQuote(_ s: String) -> String {
        if s.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Splits "extra args" the way a shell would for simple quoting.
    static func splitArgs(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character? = nil, has = false
        for ch in s {
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
            } else if ch == "'" || ch == "\"" {
                quote = ch; has = true
            } else if ch == " " || ch == "\t" {
                if has || !cur.isEmpty { out.append(cur); cur = ""; has = false }
            } else {
                cur.append(ch)
            }
        }
        if has || !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Parses quick-connect text such as "user@host:2222" or "host".
    static func quickSession(_ text: String) -> Session? {
        var t = text.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("ssh ") { t = String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        var user = "", host = t, port = 22
        if let at = t.lastIndex(of: "@") {
            user = String(t[..<at]); host = String(t[t.index(after: at)...])
        }
        if let colon = host.lastIndex(of: ":"), !host.contains("]"), host.filter({ $0 == ":" }).count == 1,
           let p = Int(host[host.index(after: colon)...]) {
            port = p; host = String(host[..<colon])
        }
        guard !host.isEmpty else { return nil }
        var s = Session(name: t, kind: .ssh, host: host, port: port, username: user)
        s.name = t
        return s
    }
}
