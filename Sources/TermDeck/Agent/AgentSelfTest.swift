import AppKit

/// `TermDeck --agent-selftest`: classifier, policy, and the full MCP path
/// (a real `--mcp` bridge process ↔ socket ↔ service) with stubbed SSH and
/// approvals. Never touches the user's settings, sessions or servers.
@MainActor
enum AgentSelfTest {
    static func run() -> Int32 {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            if ok { pass += 1 } else { fail += 1; print("FAIL \(name) \(detail)") }
        }

        let pol0 = AgentPolicy(enabled: true, mode: .readOnly)
        // 1. Read-only classifier
        let ro = ["ls -la /var/log", "df -h", "free -m && uptime", "docker ps -a", "docker logs --tail 100 api 2>&1 | grep -i error",
                  "journalctl -u nginx --no-pager -n 200", "systemctl status nginx", "cat /etc/os-release", "ps aux | sort -k3 -nr | head",
                  "tail -n 50 /var/log/syslog", "ip addr show", "ss -tlnp", "kubectl get pods -A", "docker compose ps", "find /var/log -name '*.gz'",
                  "grep -r foo /etc 2>/dev/null", "uname -a; hostname", "nginx -t", "docker stats --no-stream", "crontab -l",
                  "cut -d' ' -f1 /var/log/nginx/access.log | sort | uniq -c | sort -nr | head", "ls -la $HOME", "date +%F",
                  "systemctl --no-pager status nginx", "docker container ls", "grep -c 'a|b;c>d' /var/log/x", "timeout 5 df -h"]
        let rw = ["rm -rf /tmp/x", "echo hi > /etc/motd", "systemctl restart nginx", "docker restart api", "sed -i s/a/b/ f", "find / -delete",
                  "find . -exec rm {} +", "cat $(echo /etc/passwd)", "ls `pwd`", "apt-get install -y htop", "kubectl delete pod x",
                  "ip link set eth0 down", "sudo cat /etc/shadow", "curl -X POST http://x", "docker compose up -d", "touch /tmp/a",
                  "sleep 100 &", "awk 'BEGIN{system(\"id\")}'", "date -s '2020-01-01'", "hostname newname", "tee /etc/x", "xargs rm",
                  "dmesg -C", "journalctl --vacuum-time=1d", "crontab -r", "mv a b", "echo x >> y", "cat <<EOF > f",
                  // Bypasses found in review:
                  "echo 'touch /tmp/pwn' | env sh", "echo id | bash", "ls /tmp\r\nrm foo", "echo hi >\u{200D}x", "ls /tmp\u{202E}",
                  "sort -o /etc/passwd /dev/null", "sort -S1 --compress-program=sh f", "uniq /dev/null /etc/hosts", "tree -o out .",
                  "sar -o /tmp/x 1 1", "route add default gw 1.2.3.4", "arp -d 1.2.3.4", "lastlog -C -u root", "ss -K dst 1.2.3.4", "file -C",
                  "date -s2020-01-01", "date 010100002026", "dig -f /etc/hosts", "sed '1e touch x' f", "sed -Ei s/a/b/ f",
                  "awk 'BEGIN{system (\"id\")}'", "find . \"-delete\"", "find . '-exec' touch x +", "find . -ex\\ec touch x +", "find . *",
                  "dmesg \"-c\"", "docker --config ps run --rm -v /:/h alpine chroot /h id", "docker --config ps rm -f web",
                  "kubectl -n get delete pod x", "kubectl rollout restart deploy/a -n status", "kubectl config set-context --current --namespace view",
                  "kubectl auth reconcile -f x.yaml -n can-i", "kubectl get secrets -A -o yaml", "kubectl get pods --server=https://evil",
                  "docker compose config -o /tmp/x", "docker inspect web", "/tmp/evil.sh --help", "./deploy.sh -h", "/tmp/ls",
                  "ls 2>/dev/nullx", "ls >&2foo", "ls &>/dev/nullx", "cat /etc/shadow", "cat ~/.ssh/id_rsa", "ps eww", "printenv",
                  "systemctl -H status restart nginx", "ip -b cmds a", "FOO=1 ls", "ls ${IFS}-la", "ls $IFS", "echo $(id)",
                  "nginx -c /tmp/evil.conf -t", "cat /proc/1/environ", "grep -r password /etc", "ls \\; rm x",
                  // Second review: quotes, globs, abbreviations and app configs.
                  "cat /etc/sha''dow", "cat /etc/shad?w", "cat ~/.ssh/id_r*", "cat /proc/1/envir?n", "head /root/.aws/cred*",
                  "ip link s eth0 down", "ip l s dev eth0 down", "sort --outp=/etc/x f", "sort --compr=/tmp/a f", "ss --kil dst 1.2.3.4",
                  "journalctl --rotat", "journalctl --cursor-file=/etc/x", "systemctl --ho=evil status", "cat /var/www/html/wp-config.php",
                  "cat /opt/app/config/application.yml", "kubectl get cm -A -o yaml", "kubectl get configmap app -o json"]
        for c in ro { check("readonly: \(c)", CommandClassifier.isReadOnly(c)) }
        for c in rw { check("not readonly: \(c)", !CommandClassifier.isReadOnly(c)) }

        for c in ["grep -i error /var/log/*.log", "ls /etc/*.conf", "tail -n 20 /var/log/nginx/*.log", "cat /proc/meminfo", "ip link show"] {
            check("readonly (second review): \(c)", CommandClassifier.isReadOnly(c))
        }
        let trusted = AgentPolicy(enabled: true, mode: .trusted)
        for c in ["ip link set eth0 down", "ip l s eth0 down", "ss --kill dst 1.2.3.4", "sort --output=/etc/x f", "ip addr flush dev eth0"] {
            check("trusted asks: \(c)", trusted.decide(command: c, grant: false) == .askDestructive)
        }
        check("classifier keeps quoted pipe literal", CommandClassifier.parse("grep 'a|b' f")?.count == 1)
        check("sudo never covered by a grant", pol0.decide(command: "sudo useradd bob", grant: true) == .ask)
        check("secrets never covered by a grant", pol0.decide(command: "cat /root/.aws/credentials", grant: true) == .ask)
        check("trusted still asks for secrets", AgentPolicy(enabled: true, mode: .trusted).decide(command: "cat /etc/shadow", grant: false) == .ask)
        check("blocked folder nested", !AgentPolicy(enabled: true, blockedFolders: ["Secret"]).allows({ var x = Session(name: "x", kind: .ssh, host: "h", port: 22, username: "u"); x.folder = ["Acme", "Secret"]; return x }()))

        // 2. Policy
        var pol = AgentPolicy(enabled: true, mode: .readOnly, blockedFolders: ["Blocked"])
        check("ro mode runs reads", pol.decide(command: "df -h", grant: false) == .run)
        check("ro mode asks writes", pol.decide(command: "mkdir /srv/new", grant: false) == .ask)
        check("destructive always asks", pol.decide(command: "rm -rf /var/lib/docker", grant: true) == .askDestructive)
        check("grant runs writes", pol.decide(command: "mkdir /srv/new", grant: true) == .run)
        pol.mode = .ask
        check("ask mode asks reads", pol.decide(command: "df -h", grant: false) == .ask)
        pol.mode = .trusted
        check("trusted runs writes", pol.decide(command: "mkdir /srv/new", grant: false) == .run)
        check("service restart counts as destructive", pol.decide(command: "systemctl restart nginx", grant: false) == .askDestructive)
        check("trusted still asks destructive", pol.decide(command: "reboot", grant: false) == .askDestructive)

        // 3. End to end through a real bridge process
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("tdk-agent-\(getpid())")
        mkdir(dir, 0o700)
        let sock = (dir as NSString).appendingPathComponent("a.sock")
        setenv("TERMDECK_AGENT_SOCKET", sock, 1)

        var web = Session(name: "Web 1", kind: .ssh, host: "10.0.0.5", port: 22, username: "ops"); web.folder = ["Acme", "PROD"]
        var db = Session(name: "DB 1", kind: .ssh, host: "10.0.0.6", port: 2222, username: "dba"); db.folder = ["Acme", "PROD"]
        var secret = Session(name: "Secret box", kind: .ssh, host: "10.9.9.9", port: 22, username: "root"); secret.folder = ["Blocked"]
        let svc = AgentService.shared
        svc.sessionSource = { [web, db, secret] }
        var executed: [String] = []
        var approvals: [AgentApprovalRequest] = []
        svc.executor = { s, script, _ in
            await MainActor.run { executed.append(script) }
            return AgentExec.Result(code: script.contains("false") ? 1 : 0, out: "ran on \(s.host): \(script)\n", err: "", timedOut: false, truncated: false)
        }
        svc.approver = { req in
            approvals.append(req)
            if req.command.contains("deny-me") { return .deny }
            if req.command.contains("grant-me") { return .allowForSession }
            return .allowOnce
        }
        AgentPolicy.override = AgentPolicy(enabled: true, mode: .readOnly, blockedFolders: ["Blocked"])
        svc.start()
        defer { svc.stop(); AgentPolicy.override = nil; unsetenv("TERMDECK_AGENT_SOCKET"); try? FileManager.default.removeItem(atPath: dir) }

        let bridge = Process()
        bridge.executableURL = URL(fileURLWithPath: Bundle.main.executablePath!)
        bridge.arguments = ["--mcp"]
        var env = ProcessInfo.processInfo.environment
        env["TERMDECK_AGENT_SOCKET"] = sock
        bridge.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        bridge.standardInput = inPipe; bridge.standardOutput = outPipe; bridge.standardError = FileHandle.nullDevice
        let out = LockedData()
        outPipe.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if !d.isEmpty { out.append(d) } }
        guard (try? bridge.run()) != nil else { print("FAIL could not start bridge"); return 1 }
        defer { if bridge.isRunning { bridge.terminate() } }

        var nextID = 0
        func rpc(_ method: String, _ params: [String: Any] = [:]) -> [String: Any]? {
            nextID += 1
            let id = nextID
            var d = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            d.append(0x0A)
            inPipe.fileHandleForWriting.write(d)
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                for line in String(decoding: out.value, as: UTF8.self).split(separator: "\n") {
                    if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], o["id"] as? Int == id { return o }
                }
            }
            return nil
        }
        func tool(_ name: String, _ args: [String: Any]) -> (text: String, isError: Bool) {
            guard let r = rpc("tools/call", ["name": name, "arguments": args])?["result"] as? [String: Any] else { return ("<no reply>", true) }
            let text = (r["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            return (text, r["isError"] as? Bool ?? false)
        }

        let ini = rpc("initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "claude-code", "version": "9"], "capabilities": [:]])
        let res = ini?["result"] as? [String: Any]
        check("initialize", (res?["serverInfo"] as? [String: Any])?["name"] as? String == "termdeck", "\(String(describing: ini))")
        check("protocol echo", res?["protocolVersion"] as? String == "2025-06-18")
        let tl = (rpc("tools/list")?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        check("tools/list", tl.count == AgentTools.definitions.count, "\(tl.count)")
        check("unknown method", (rpc("nope/nope")?["error"] as? [String: Any])?["code"] as? Int == -32601)

        let ls = tool("list_sessions", [:])
        check("list shows allowed", ls.text.contains("Web 1") && ls.text.contains("DB 1"), ls.text)
        check("list hides blocked", !ls.text.contains("Secret"), ls.text)
        check("list query", tool("list_sessions", ["query": "dba"]).text.contains("DB 1"))

        approvals.removeAll(); executed.removeAll()
        let r1 = tool("run_command", ["session": web.id.uuidString, "command": "df -h"])
        check("read-only runs without approval", !r1.isError && r1.text.contains("ran on 10.0.0.5: df -h") && approvals.isEmpty, r1.text)
        check("exit code reported", r1.text.hasPrefix("exit_code: 0"), r1.text)
        let r2 = tool("run_command", ["session": "Web 1", "command": "mkdir -p /srv/app/releases"])
        check("write asks then runs", !r2.isError && approvals.count == 1 && approvals.last?.destructive == false, r2.text)
        check("client label from bridge", approvals.last?.client.label.hasPrefix("Claude Code") == true, approvals.last?.client.label ?? "")
        let r3 = tool("run_command", ["session": "ops@10.0.0.5", "command": "touch deny-me"])
        check("denied returns error", r3.isError && r3.text.contains("denied") && !executed.contains("touch deny-me"), r3.text)
        let r4 = tool("run_command", ["session": web.id.uuidString, "command": "rm -rf /var/lib/app"])
        check("destructive flagged", approvals.last?.destructive == true && !r4.isError)
        _ = tool("run_command", ["session": db.id.uuidString, "command": "touch grant-me"])
        let before = approvals.count
        _ = tool("run_command", ["session": db.id.uuidString, "command": "mkdir -p /srv/db/backups"])
        check("30-min grant skips approval", approvals.count == before)
        _ = tool("run_command", ["session": db.id.uuidString, "command": "reboot"])
        check("grant never covers destructive", approvals.count == before + 1)
        let r5 = tool("run_command", ["session": secret.id.uuidString, "command": "id"])
        check("blocked folder refused", r5.isError && r5.text.contains("blocked"), r5.text)
        let r6 = tool("run_command", ["session": "nobody", "command": "id"])
        check("unknown session", r6.isError && r6.text.contains("No session"), r6.text)
        let r7 = tool("run_command", ["session": web.id.uuidString, "command": "false"])
        check("non-zero exit is a result", !r7.isError && r7.text.hasPrefix("exit_code: 1"), r7.text)
        let rf = tool("read_file", ["session": web.id.uuidString, "path": "/var/log/syslog", "max_bytes": 1000])
        check("read_file", !rf.isError && executed.last?.contains("tail -c 1000") == true && executed.last?.contains("/var/log/syslog") == true, executed.last ?? "")
        let rq = tool("read_file", ["session": web.id.uuidString, "path": "/tmp/a'; rm -rf /; '"])
        check("read_file quotes path", executed.last?.contains("rm -rf /;") == true && executed.last?.contains("'\\''") == true && !rq.isError, executed.last ?? "")
        check("list_tabs", !tool("list_tabs", [:]).isError)

        AgentPolicy.override?.enabled = false
        let off = tool("list_sessions", [:])
        check("disabled refuses", off.isError && off.text.contains("turned off"), off.text)
        AgentPolicy.override?.enabled = true

        // 4. A process that isn't TermDeck is refused by the socket.
        let nc = Process()
        nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        nc.arguments = ["-U", sock]
        let ncIn = Pipe(), ncOut = Pipe()
        nc.standardInput = ncIn; nc.standardOutput = ncOut; nc.standardError = FileHandle.nullDevice
        if (try? nc.run()) != nil {
            ncIn.fileHandleForWriting.write(Data("{\"id\":\"x\",\"tool\":\"list_sessions\",\"args\":{}}\n".utf8))
            let ncData = LockedData()
            ncOut.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if !d.isEmpty { ncData.append(d) } }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, ncData.value.isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            let reply = String(decoding: ncData.value, as: UTF8.self)
            check("foreign peer denied", reply.contains("denied") && !reply.contains("Web 1"), reply)
            nc.terminate()
        } else {
            check("nc available", false)
        }

        print("\(pass) passed, \(fail) failed")
        return fail == 0 ? 0 : 1
    }
}
