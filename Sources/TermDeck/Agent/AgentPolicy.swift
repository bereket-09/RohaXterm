import Foundation

/// Settings and decisions for AI tools (Claude Code, VS Code, Claude Desktop,
/// Cursor …) that use TermDeck's sessions through MCP.
///
/// Off by default. When on, every call is checked here first:
/// - sessions in blocked folders are invisible to agents;
/// - commands are classified (read-only / normal / destructive) and either run
///   or wait for the user's approval in TermDeck, depending on the mode;
/// - destructive commands always need approval, whatever the mode.
enum AgentMode: String, CaseIterable, Identifiable {
    /// Every command and every keystroke needs approval.
    case ask
    /// Read-only commands (ls, cat, df, docker ps, journalctl …) run straight away; anything else asks.
    case readOnly = "readonly"
    /// Everything runs without asking, except commands flagged as destructive.
    case trusted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ask: "Ask before every command"
        case .readOnly: "Run read-only commands, ask for the rest"
        case .trusted: "Run everything, ask only for destructive commands"
        }
    }
}

struct AgentPolicy {
    var enabled = false
    var mode: AgentMode = .readOnly
    /// Top-level folders agents may not see or use.
    var blockedFolders: Set<String> = []

    static let defaultsKeys = (enabled: "agentEnabled", mode: "agentMode", blocked: "agentBlockedFolders")

    /// Set by self-tests so they never read or change the user's settings.
    nonisolated(unsafe) static var override: AgentPolicy?

    static var current: AgentPolicy {
        if let o = override { return o }
        let d = UserDefaults.standard
        return AgentPolicy(enabled: d.bool(forKey: defaultsKeys.enabled),
                           mode: AgentMode(rawValue: d.string(forKey: defaultsKeys.mode) ?? "") ?? .readOnly,
                           blockedFolders: Set(d.stringArray(forKey: defaultsKeys.blocked) ?? []))
    }

    /// A session is hidden when its top folder — or any folder above it, so a
    /// blocked folder moved under another one stays blocked — is on the list.
    func allows(_ s: Session) -> Bool {
        !s.folder.contains { blockedFolders.contains($0) }
    }

    enum Decision: Equatable { case run, ask, askDestructive }

    /// What to do with a command. `grant` = the user allowed this client on this session for a while.
    func decide(command: String, grant: Bool) -> Decision {
        if !CommandSafety.findings(in: command).filter({ !$0.label.hasPrefix("runs with sudo") }).isEmpty { return .askDestructive }
        // A 30-minute grant never covers sudo or anything touching secrets.
        if grant && !CommandClassifier.usesSudo(command) && !CommandClassifier.touchesSecrets(command) { return .run }
        switch mode {
        case .ask: return .ask
        case .readOnly: return CommandClassifier.isReadOnly(command) ? .run : .ask
        case .trusted: return CommandClassifier.touchesSecrets(command) ? .ask : .run
        }
    }
}

/// Conservative test for "this command only reads". It parses the command the
/// way a POSIX shell would (quotes, operators, redirections) and refuses
/// anything it can't reason about, so the worst case is an extra approval.
enum CommandClassifier {
    struct Segment { var words: [String]; var unquotedGlob: Bool }

    static func isReadOnly(_ raw: String) -> Bool {
        guard let segs = parse(raw), !segs.isEmpty else { return false }
        if touchesSecrets(raw) { return false }
        // Also check the words as the shell will see them: quotes removed (`sha''dow` → shadow).
        if segs.contains(where: { touchesSecrets($0.words.joined(separator: " ")) }) { return false }
        return segs.allSatisfy(segmentIsReadOnly)
    }

    /// Commands that print what is inside files. With an unquoted glob (`cat /etc/shad?w`,
    /// `cat ~/.ssh/id_r*`) the real file name is unknown until the shell expands it, so the
    /// secret check above can't see it: only log folders are allowed without asking.
    private static let contentReaders: Set<String> = [
        "cat", "tac", "head", "tail", "grep", "egrep", "fgrep", "zgrep", "zcat", "bzcat", "xzcat", "nl", "fold", "rev",
        "strings", "diff", "cmp", "comm", "jq", "cut", "column", "sort", "uniq", "tr", "md5sum", "sha1sum", "sha256sum",
    ]
    private static func globIsSafe(_ word: String) -> Bool {
        guard word.contains(where: { "*?[]".contains($0) }) else { return true }
        return word.hasPrefix("/var/log/") && !word.contains("..")
    }

    /// GNU tools accept any unambiguous abbreviation of a long option: `--outp=` is `--output=`.
    /// True when `arg` is `dangerous` or an abbreviation of it (with or without `=value`).
    static func isLongOption(_ arg: String, _ dangerous: [String]) -> Bool {
        guard arg.hasPrefix("--"), arg.count > 2 else { return false }
        let opt = String(arg.split(separator: "=", maxSplits: 1).first ?? "")
        guard opt.count >= 3 else { return false }
        return dangerous.contains { $0.hasPrefix(opt) }
    }

    static func usesSudo(_ raw: String) -> Bool {
        raw.range(of: #"(^|[\s;|&(`])(sudo|su|doas|pkexec)(\s|$)"#, options: .regularExpression) != nil
    }

    /// Paths and words that point at credentials: reading them still needs the user's OK.
    static let secretMarkers = [
        "shadow", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".pem", ".key", ".p12", ".pfx", ".jks", ".keystore",
        "credential", "kubeconfig", ".kube/config", ".env", "environ", "_history", ".netrc", ".pgpass", "my.cnf",
        "secret", "token", "password", "passwd-", "htpasswd", ".git-credentials", "private", "vault", ".npmrc", ".pypirc",
        ".docker/config.json", ".aws/", ".azure/", ".gcloud", "authorized_keys", "known_hosts", "/etc/ssh/",
        // Application configs that usually hold database or API credentials.
        "wp-config", "application.yml", "application.yaml", "application.properties", "appsettings", "settings.py",
        "database.yml", "config.php", "configuration.php", "local.php", ".my.cnf", "odbc.ini", "tnsnames", "server.xml",
        "context.xml", "standalone.xml", "jaas", "sasl", "redis.conf", "pg_hba", "keyfile", "configmap",
    ]
    static func touchesSecrets(_ raw: String) -> Bool {
        let l = raw.lowercased()
        return secretMarkers.contains { l.contains($0) }
    }

    private static let safeVars: Set<String> = ["HOME", "USER", "LOGNAME", "PWD", "HOSTNAME"]

    /// Splits a command into simple commands with quotes removed. nil = refuse.
    static func parse(_ raw: String) -> [Segment]? {
        let sc = Array(raw.unicodeScalars)
        guard !sc.isEmpty, sc.count < 4000 else { return nil }
        // Printable ASCII, space, tab and newline only: no CR, NUL, escape
        // sequences, bidi or zero-width characters that could hide something.
        guard sc.allSatisfy({ ($0.value >= 0x20 && $0.value < 0x7F) || $0 == "\n" || $0 == "\t" }) else { return nil }
        let c = sc.map(Character.init)
        var segs: [Segment] = []
        var words: [String] = [], cur = "", inWord = false, glob = false
        func endWord() { if inWord { words.append(cur); cur = ""; inWord = false } }
        func endSeg() { endWord(); if !words.isEmpty { segs.append(Segment(words: words, unquotedGlob: glob)) }; words = []; glob = false }
        func isBoundary(_ k: Int) -> Bool { k >= c.count || " \t\n;|&".contains(c[k]) }
        var i = 0
        while i < c.count {
            let ch = c[i]
            switch ch {
            case "'":
                guard let j = c[(i + 1)...].firstIndex(of: "'") else { return nil }
                cur += String(c[(i + 1)..<j]); inWord = true; i = j + 1; continue
            case "\"":
                guard let j = c[(i + 1)...].firstIndex(of: "\"") else { return nil }
                let body = c[(i + 1)..<j]
                if body.contains(where: { "$`\\!".contains($0) }) { return nil }
                cur += String(body); inWord = true; i = j + 1; continue
            case "$":
                // Only a few well-known variables, never ${…}, $(…), $IFS tricks.
                var j = i + 1, name = ""
                while j < c.count, c[j].isLetter || c[j] == "_" { name.append(c[j]); j += 1 }
                guard safeVars.contains(name), j >= c.count || !(c[j].isLetter || c[j].isNumber || c[j] == "_") else { return nil }
                cur += "$" + name; inWord = true; i = j; continue
            case "\\", "`", "(", ")", "{", "}", "<", "!", "#", "^": return nil
            case "*", "?", "[", "]": glob = true; cur.append(ch); inWord = true
            case " ", "\t": endWord()
            case "\n", ";": endSeg()
            case "|":
                endSeg()
                if i + 1 < c.count, c[i + 1] == "|" { i += 1 }
            case "&":
                if i + 1 < c.count, c[i + 1] == "&" { endSeg(); i += 2; continue }
                if i + 1 < c.count, c[i + 1] == ">" {   // &>/dev/null
                    guard inWord == false else { return nil }
                    guard let next = redirectTarget(c, from: i + 2) else { return nil }
                    i = next; continue
                }
                return nil   // backgrounding
            case ">":
                // Allowed: [1|2]>/dev/null and [1|2]>&[1|2]; nothing that writes a file.
                if inWord {
                    if cur == "1" || cur == "2" { cur = ""; inWord = false } else { endWord() }
                }
                if i + 1 < c.count, c[i + 1] == "&" {
                    guard i + 2 < c.count, "12".contains(c[i + 2]), isBoundary(i + 3) else { return nil }
                    i += 3; continue
                }
                guard let next = redirectTarget(c, from: i + 1) else { return nil }
                i = next; continue
            default:
                cur.append(ch); inWord = true
            }
            i += 1
        }
        endSeg()
        return segs
    }

    /// After `>`: optional spaces, then exactly /dev/null. Returns the index after it.
    private static func redirectTarget(_ c: [Character], from k: Int) -> Int? {
        var j = k
        while j < c.count, c[j] == " " || c[j] == "\t" { j += 1 }
        let target = Array("/dev/null")
        guard j + target.count <= c.count, Array(c[j..<(j + target.count)]) == target else { return nil }
        let end = j + target.count
        guard end >= c.count || " \t\n;|&".contains(c[end]) else { return nil }
        return end
    }

    private static let simple: Set<String> = [
        "ls", "ll", "la", "cat", "tac", "head", "tail", "grep", "egrep", "fgrep", "zgrep", "zcat", "bzcat", "xzcat",
        "wc", "cut", "tr", "column", "nl", "jq", "stat", "du", "df", "free", "uptime", "uname",
        "whoami", "id", "groups", "pgrep", "pidof", "w", "who", "last", "lsblk", "lscpu", "lsmem", "lsof", "lspci",
        "lsusb", "netstat", "nslookup", "host", "getent", "echo", "printf", "pwd", "which",
        "type", "readlink", "realpath", "basename", "dirname", "md5sum", "sha1sum", "sha256sum", "nproc",
        "vmstat", "iostat", "mpstat", "test", "[", "true", "false", "locale",
        "fold", "rev", "strings", "diff", "cmp", "comm", "seq", "sleep",
        "getenforce", "sestatus", "numfmt", "cal",
    ]
    private static let switched: Set<String> = [
        "hostname", "date", "nginx", "apachectl", "httpd", "find", "top", "ping", "ping6", "ip", "journalctl", "dmesg",
        "systemctl", "service", "docker", "podman", "docker-compose", "kubectl", "oc", "crontab", "mount", "timedatectl",
        "hostnamectl", "loginctl", "localectl", "sort", "uniq", "tree", "ss", "file", "dig", "ps",
    ]

    /// Letters of the short-option clusters: `-rno x` → "rno".
    private static func shortFlags(_ a: [String]) -> String {
        a.filter { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.count > 1 }.map { String($0.dropFirst()) }.joined()
    }

    private static func segmentIsReadOnly(_ seg: Segment) -> Bool {
        var words = seg.words
        guard !words.isEmpty else { return false }
        // `timeout 5 cmd …` / `nice cmd …`: look at the wrapped command (options on the wrapper: ask).
        while let w = words.first, ["timeout", "nice", "time", "command"].contains(w) {
            words.removeFirst()
            if let n = words.first, Double(n.trimmingCharacters(in: CharacterSet(charactersIn: "smhd"))) != nil { words.removeFirst() }
            guard let f = words.first, !f.hasPrefix("-") else { return false }
        }
        var name = words[0]
        if name.contains("=") { return false }   // VAR=value cmd
        if name.contains("/") {
            let dir = (name as NSString).deletingLastPathComponent
            guard ["/bin", "/usr/bin", "/sbin", "/usr/sbin"].contains(dir) else { return false }
            name = (name as NSString).lastPathComponent
        }
        let cmd = name
        let rest = Array(words.dropFirst())
        let args = Set(rest)
        let known = simple.contains(cmd) || switched.contains(cmd)
        guard known else { return false }
        if rest.count == 1, ["--version", "-V", "--help"].contains(rest[0]) { return true }
        let flags = shortFlags(rest)
        if contentReaders.contains(cmd), seg.unquotedGlob, !rest.allSatisfy(globIsSafe) { return false }
        switch cmd {
        case "hostname":
            return rest.allSatisfy { ["-f", "-s", "-i", "-I", "-d", "-A", "--fqdn", "--short", "--all-ip-addresses", "--ip-address", "--domain"].contains($0) }
        case "date":
            var k = 0
            while k < rest.count {
                let a = rest[k]
                if a == "-d" || a == "--date" { k += 2; continue }
                if a.hasPrefix("+") || ["-u", "--utc", "-R", "-I", "--iso-8601", "--rfc-email"].contains(a)
                    || a.hasPrefix("--iso-8601=") || a.hasPrefix("--rfc-3339=") || a.hasPrefix("--date=") { k += 1; continue }
                return false
            }
            return true
        case "nginx", "apachectl", "httpd":
            return !rest.isEmpty && rest.allSatisfy { ["-t", "-T", "-v", "-V", "-q", "-S", "configtest"].contains($0) }
        case "find":
            if seg.unquotedGlob { return false }
            return !rest.contains { a in ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"].contains { a.hasPrefix($0) } }
        case "top": return args.contains("-b") || args.contains("-l")
        case "ping", "ping6": return rest.contains { $0 == "-c" || $0.hasPrefix("-c") } && !flags.contains("f")
        case "ip": return !rest.contains { ["-b", "-batch", "-force"].contains($0) || $0.hasPrefix("-b") } && ipIsReadOnly(rest)
        case "journalctl":
            // --cursor-file writes a file; the rest change the journal.
            return !rest.contains { isLongOption($0, ["--vacuum-size", "--vacuum-time", "--vacuum-files", "--rotate", "--flush", "--sync",
                                                      "--relinquish-var", "--smart-relinquish-var", "--setup-keys", "--update-catalog",
                                                      "--cursor-file", "--new-id128"]) }
        case "dmesg":
            return !flags.contains { "cCDEn".contains($0) } && !rest.contains { isLongOption($0, ["--clear", "--read-clear", "--console-off", "--console-on", "--console-level"]) }
        case "systemctl": return systemctlIsReadOnly(rest)
        case "service": return rest.count == 2 && rest[1] == "status" || rest == ["--status-all"]
        case "docker", "podman": return dockerIsReadOnly(rest)
        case "docker-compose": return composeIsReadOnly(rest)
        case "kubectl", "oc": return kubectlIsReadOnly(rest)
        case "crontab": return rest == ["-l"] || (rest.count == 3 && rest[0] == "-l" && rest[1] == "-u") || (rest.count == 3 && rest[0] == "-u" && rest[2] == "-l")
        case "mount": return rest.isEmpty || rest == ["-l"]
        case "timedatectl", "hostnamectl", "loginctl", "localectl": return rest.isEmpty || ["status", "show", "list-sessions", "list-users", "show-session"].contains(rest[0])
        case "sort":
            // -o / --output writes a file, --compress-program runs one, -T writes temp files elsewhere.
            return !flags.contains { "oT".contains($0) } && !rest.contains { isLongOption($0, ["--output", "--compress-program", "--temporary-directory"]) }
        case "uniq": return rest.filter { !$0.hasPrefix("-") }.count <= 1
        case "tree": return !flags.contains { "oRH".contains($0) } && !rest.contains { $0.hasPrefix("--o") }
        case "ss": return !flags.contains("K") && !rest.contains { isLongOption($0, ["--kill"]) }
        case "file": return !flags.contains("C") && !rest.contains { isLongOption($0, ["--compile"]) }
        case "dig": return !flags.contains("f")
        case "ps":
            // BSD-style `ps eww` prints every process's environment (secrets).
            return !rest.contains { !$0.hasPrefix("-") && $0.contains("e") }
        default: return simple.contains(cmd)
        }
    }

    private static func ipIsReadOnly(_ a: [String]) -> Bool {
        let words = a.filter { !$0.hasPrefix("-") }
        guard let obj = words.first else { return true }
        let objects = ["a", "addr", "address", "r", "route", "l", "link", "n", "neigh", "neighbour", "rule", "maddr"]
        guard objects.contains(obj) else { return false }
        guard words.count > 1 else { return true }
        // Not "s": iproute2 matches abbreviations in its own order, and `ip link s` is `ip link set`.
        return ["show", "list", "ls", "get"].contains(words[1])
    }

    private static func systemctlIsReadOnly(_ a: [String]) -> Bool {
        // Never another host/machine/root.
        if a.contains(where: { ["-H", "-M"].contains($0) || isLongOption($0, ["--host", "--machine", "--root", "--image"]) }) { return false }
        let safeBefore: Set<String> = ["--no-pager", "-l", "--full", "-a", "--all", "--user", "--system", "--failed", "--plain", "--no-legend", "-q", "--quiet"]
        var i = 0
        while i < a.count, a[i].hasPrefix("-") {
            guard safeBefore.contains(a[i]) || ["--type=", "--state=", "--lines=", "--output=", "--property="].contains(where: a[i].hasPrefix) else { return false }
            i += 1
        }
        guard i < a.count else { return true }
        return ["status", "is-active", "is-enabled", "is-failed", "is-system-running", "list-units", "list-unit-files",
                "list-timers", "list-sockets", "list-dependencies", "list-jobs", "show", "cat", "get-default"].contains(a[i])
    }

    /// The verb must come first (`docker ps …`): global options before it could hide the real verb or point at another daemon.
    private static func dockerIsReadOnly(_ a: [String]) -> Bool {
        guard let verb = a.first else { return true }
        if verb.hasPrefix("-") { return false }
        if ["ps", "logs", "images", "version", "info", "top", "port", "diff", "history", "events"].contains(verb) { return true }
        if verb == "stats" { return a.contains("--no-stream") }
        if verb == "compose" { return composeIsReadOnly(Array(a.dropFirst())) }
        guard a.count > 1 else { return false }
        if ["container", "image", "network", "volume", "context", "node", "service", "stack", "system"].contains(verb) {
            return ["ls", "list", "ps", "logs", "df", "history", "top", "port"].contains(a[1])
        }
        return false   // inspect shows container environments (often secrets): ask.
    }

    private static func composeIsReadOnly(_ a: [String]) -> Bool {
        if a.contains(where: { $0 == "-o" || $0.hasPrefix("--output") }) { return false }
        var i = 0
        while i < a.count, a[i].hasPrefix("-") {
            guard ["-f", "--file", "-p", "--project-name", "--profile", "--project-directory"].contains(a[i]) else { return false }
            i += 2
        }
        guard i < a.count else { return true }
        // `config` prints resolved secrets: ask.
        return ["ps", "logs", "ls", "images", "top", "version", "port", "events"].contains(a[i])
    }

    private static func kubectlIsReadOnly(_ a: [String]) -> Bool {
        guard let verb = a.first, !verb.hasPrefix("-") else { return a.isEmpty }
        // Never another API server or identity (that would send the user's credentials elsewhere).
        let forbidden = ["--server", "-s", "--kubeconfig", "--token", "--as", "--username", "--password", "--certificate-authority",
                         "--client-certificate", "--client-key", "--insecure-skip-tls-verify", "--tls-server-name", "--cluster", "--user"]
        if a.contains(where: { w in forbidden.contains { w == $0 || w.hasPrefix($0 + "=") } }) { return false }
        if a.contains(where: { $0.lowercased().contains("secret") }) { return false }
        // ConfigMaps often hold passwords and connection strings: dumping them needs approval.
        if a.contains(where: { w in let l = w.lowercased(); return l == "cm" || l.hasPrefix("cm/") || l.hasPrefix("configmap") }) { return false }
        if verb == "cluster-info" { return !a.contains("dump") }
        return ["get", "describe", "logs", "top", "version", "api-resources", "api-versions", "explain", "events"].contains(verb)
    }
}
