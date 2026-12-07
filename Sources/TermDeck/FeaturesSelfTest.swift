import Foundation

/// `TermDeck --features-selftest`: palette search, snippets, command guard, password manager
/// references and the ssh config / Ansible / Terraform importers. Touches no real data.
@MainActor
enum FeaturesSelfTest {
    static func run() -> Int32 {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool) {
            if ok { pass += 1 } else { fail += 1; print("FAIL  \(name)") }
        }

        // Palette fuzzy search
        check("fuzzy substring", Fuzzy.score("db", in: "PROD db-01") != nil)
        check("fuzzy subsequence", Fuzzy.score("prdb", in: "PROD db-01") != nil)
        check("fuzzy miss", Fuzzy.score("xyz", in: "PROD db-01") == nil)
        check("fuzzy substring beats scatter", (Fuzzy.score("gw", in: "gw-01") ?? 0) > (Fuzzy.score("gw", in: "grafana web") ?? 0))

        // Snippets
        let sn = Snippet(name: "t", command: "tail -n {{lines:100}} {{file}} # on {{host}}")
        check("snippet variables", sn.variables.map(\.name) == ["lines", "file"])
        let target = Session(name: "gw-01", kind: .ssh, host: "192.0.2.10", port: 22, username: "ops")
        check("snippet resolve", sn.resolved(values: ["file": "/var/log/syslog"], session: target) == "tail -n 100 /var/log/syslog # on 192.0.2.10")
        check("runbook lines", Snippet(name: "r", command: "a\n\nb").lines == ["a", "b"])

        // Command guard
        check("guard rm -rf", !CommandGuard.risks("rm -rf /var/lib/app").isEmpty)
        check("guard ls", CommandGuard.risks("ls -la").isEmpty)
        check("guard bare sudo ignored", CommandGuard.risks("sudo systemctl status nginx").isEmpty)
        check("guard prompt line", CommandGuard.typedCommand(fromPromptLine: "ops@gw-01:~$ reboot") == "reboot")
        var prod = target; prod.tags = ["prod"]
        check("guard prod tag", CommandGuard.isProduction(prod) && !CommandGuard.isProduction(target))
        var never = prod; never.commandGuard = .never
        check("guard per-session never", !CommandGuard.applies(to: never))
        var always = target; always.commandGuard = .always
        check("guard per-session always", CommandGuard.applies(to: always))

        // Password manager references
        check("op ref", ExternalSecrets.command(for: "op://Ops/gw-01/password")?.args == ["read", "--no-newline", "op://Ops/gw-01/password"])
        check("bw ref", ExternalSecrets.command(for: "bw:gw-01")?.args == ["get", "password", "gw-01", "--nointeraction"])
        check("unknown ref", ExternalSecrets.command(for: "hunter2") == nil)
        check("newline ref rejected", ExternalSecrets.command(for: "op://a/b\nc") == nil)

        // ~/.ssh/config
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tdk-import-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfg = dir.appendingPathComponent("config")
        try? """
        Host *
          ServerAliveInterval 30
        Host gw-01 gw01
          HostName 192.0.2.10
          User ops
          Port 2222
          IdentityFile ~/.ssh/id_ed25519
          ProxyJump jump@198.51.100.5:2200
        Match host foo
          User nobody
        Host db-?
          User x
        Host web
          HostName=203.0.113.7
        """.write(to: cfg, atomically: true, encoding: .utf8)
        let ssh = ImportSources.sshConfig(url: cfg)
        check("ssh hosts", ssh.sessions.map(\.name) == ["gw-01", "gw01", "web"])
        if let g = ssh.sessions.first {
            check("ssh fields", g.host == "192.0.2.10" && g.username == "ops" && g.port == 2222 && g.keyPath == "~/.ssh/id_ed25519")
            check("ssh proxyjump", g.jumpHost == "198.51.100.5" && g.jumpUser == "jump" && g.jumpPort == 2200)
        }
        check("ssh equals syntax", ssh.sessions.last?.host == "203.0.113.7")

        // Ansible INI
        let ini = ImportSources.ansibleINI("""
        [web]
        web[01:02].example.com ansible_user=deploy
        [db]
        db1 ansible_host=198.51.100.20 ansible_port=2201
        [db:vars]
        ansible_user=dba
        [prod:children]
        web
        """)
        check("ansible ini hosts", ini.map(\.name) == ["web01.example.com", "web02.example.com", "db1"])
        check("ansible ini vars", ini.last?.vars["ansible_host"] == "198.51.100.20" && ini.last?.vars["ansible_user"] == "dba")
        let iniR = ImportSources.sessions(fromAnsible: ini, root: ["Ansible", "hosts"])
        check("ansible ini sessions", iniR.sessions.last.map { $0.host == "198.51.100.20" && $0.port == 2201 && $0.folder == ["Ansible", "hosts", "db"] } == true)

        // Ansible YAML
        let yaml = ImportSources.ansibleYAML("""
        all:
          children:
            web:
              hosts:
                web1:
                  ansible_host: 203.0.113.11
                  ansible_user: deploy
                web2:
            db:
              hosts:
                db1:
                  ansible_host: "198.51.100.21"
        """)
        check("ansible yaml hosts", yaml.map(\.name) == ["web1", "web2", "db1"])
        check("ansible yaml groups", yaml.map { $0.groups.first ?? "" } == ["web", "web", "db"])
        check("ansible yaml vars", yaml.first?.vars["ansible_host"] == "203.0.113.11" && yaml.last?.vars["ansible_host"] == "198.51.100.21")

        // Ansible JSON (ansible-inventory --list)
        let js = ImportSources.ansibleJSON(["_meta": ["hostvars": ["a": ["ansible_host": "192.0.2.30", "ansible_port": 2022]]],
                                            "all": ["children": ["ungrouped", "app"]], "app": ["hosts": ["a"]]])
        check("ansible json", js.first?.vars["ansible_port"] == "2022" && js.first?.groups == ["app"])

        // Terraform state
        let tf = """
        {"version":4,"resources":[
          {"mode":"managed","type":"aws_instance","name":"app","instances":[
            {"index_key":0,"attributes":{"id":"i-0abc","public_ip":"203.0.113.50","private_ip":"10.0.0.5","tags":{"Name":"app-0"}}},
            {"index_key":1,"attributes":{"id":"i-0abd","public_ip":"","private_ip":"10.0.0.6","tags":{"Name":"app-1"}}}]},
          {"mode":"managed","type":"digitalocean_droplet","name":"edge","instances":[{"attributes":{"name":"edge","ipv4_address":"198.51.100.60"}}]},
          {"mode":"managed","type":"aws_security_group","name":"sg","instances":[{"attributes":{"id":"sg-1"}}]},
          {"mode":"data","type":"aws_instance","name":"lookup","instances":[{"attributes":{"public_ip":"192.0.2.99"}}]}]}
        """
        let t = ImportSources.terraform(json: Data(tf.utf8), name: "prod")
        check("tf servers", t.sessions.map(\.name) == ["app-0", "app-1", "edge"])
        check("tf hosts", t.sessions.map(\.host) == ["203.0.113.50", "10.0.0.6", "198.51.100.60"])
        check("tf folders", t.sessions.first?.folder == ["Terraform", "prod", "aws"])
        let show = """
        {"values":{"root_module":{"child_modules":[{"resources":[
          {"mode":"managed","type":"hcloud_server","name":"n","index":0,"values":{"name":"node-0","ipv4_address":"192.0.2.70"}}]}]}}}
        """
        check("tf show -json", ImportSources.terraform(json: Data(show.utf8), name: "x").sessions.first?.host == "192.0.2.70")

        // Telnet negotiation
        var tp = TelnetClient.Parser()
        let (t1, r1) = tp.feed([255, 251, 1, 255, 253, 31, 72, 105, 255, 255, 255, 253, 99], size: { (80, 24) })
        check("telnet text", t1 == [72, 105, 255])
        check("telnet replies", r1 == [255, 253, 1, 255, 251, 31] + TelnetClient.naws((80, 24)) + [255, 252, 99])
        let (_, r2) = tp.feed([255, 250, 24, 1, 255, 240], size: { (80, 24) })
        check("telnet ttype", r2.starts(with: [255, 250, 24, 0]) && r2.suffix(2) == [255, 240])
        let (t3, _) = tp.feed([255], size: { (80, 24) })
        let (t4, _) = tp.feed([255, 65], size: { (80, 24) })
        check("telnet split IAC", t3.isEmpty && t4 == [255, 65])
        check("telnet input", TelnetClient.encodeInput([97, 13, 255]) == [97, 13, 0, 255, 255])
        check("vnc url", VNCLauncher.url(for: Session(name: "v", kind: .vnc, host: "192.0.2.40", port: 5901, username: "ops"))?.absoluteString == "vnc://ops@192.0.2.40:5901")

        print("features selftest: \(pass) passed, \(fail) failed")
        return fail == 0 ? 0 : 1
    }
}
