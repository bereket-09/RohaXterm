import AppKit
import Foundation

/// Imports from ~/.ssh/config, Ansible inventories and Terraform state.
/// Everything is added next to what you have: existing sessions are never changed,
/// and a host you already saved (same address, user and port) is skipped.
enum ImportSources {
    struct Result {
        var sessions: [Session] = []
        var folders: [[String]] = []
        var note = ""
    }

    // MARK: ~/.ssh/config

    static var sshConfigURL: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh/config") }

    static func sshConfig(url: URL = sshConfigURL) -> Result {
        var r = Result()
        let root = ["SSH config"]
        r.folders = [root]
        var seen = Set<String>()
        for block in sshBlocks(url: url, depth: 0) {
            for alias in block.aliases where !alias.contains("*") && !alias.contains("?") && !alias.hasPrefix("!") {
                guard seen.insert(alias).inserted else { continue }
                let o = block.options
                var s = Session(name: alias, kind: .ssh, host: o["hostname"].map { expandTokens($0, alias: alias) } ?? alias,
                                port: Int(o["port"] ?? "") ?? 22, username: o["user"] ?? "")
                s.folder = root
                if let key = o["identityfile"] { s.keyPath = key.replacingOccurrences(of: "\"", with: "") }
                if let pj = o["proxyjump"], pj.lowercased() != "none" {
                    let first = String(pj.split(separator: ",").first ?? "")
                    let (u, h, p) = splitTarget(first)
                    s.jumpHost = h; s.jumpUser = u; s.jumpPort = p ?? 22
                }
                if o["forwardagent"]?.lowercased() == "yes" { s.agentForwarding = true }
                if o["compression"]?.lowercased() == "yes" { s.compression = true }
                r.sessions.append(s)
            }
        }
        return r
    }

    struct SSHBlock { var aliases: [String]; var options: [String: String] }

    /// Host blocks in file order, following Include. Match blocks are skipped.
    static func sshBlocks(url: URL, depth: Int) -> [SSHBlock] {
        guard depth < 5, let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [SSHBlock] = []
        var current: SSHBlock?
        var inMatch = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard let k = parts.first?.lowercased() else { continue }
            let v = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            switch k {
            case "host":
                if let c = current { out.append(c) }
                current = SSHBlock(aliases: v.split(separator: " ").map(String.init), options: [:]); inMatch = false
            case "match":
                if let c = current { out.append(c) }
                current = nil; inMatch = true
            case "include":
                for pattern in v.split(separator: " ") {
                    var p = String(pattern)
                    if p.hasPrefix("~") { p = NSHomeDirectory() + p.dropFirst() }
                    else if !p.hasPrefix("/") { p = NSHomeDirectory() + "/.ssh/" + p }
                    for f in glob(p) { out += sshBlocks(url: URL(fileURLWithPath: f), depth: depth + 1) }
                }
            default:
                // First value wins, like ssh itself.
                if !inMatch, current != nil, current!.options[k] == nil { current!.options[k] = v }
            }
        }
        if let c = current { out.append(c) }
        return out
    }

    private static func expandTokens(_ v: String, alias: String) -> String {
        v.replacingOccurrences(of: "%h", with: alias).replacingOccurrences(of: "%%", with: "%")
    }

    static func glob(_ pattern: String) -> [String] {
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_matchc)).compactMap { g.gl_pathv[$0].map { String(cString: $0) } }
    }

    /// "user@host:port" → (user, host, port).
    static func splitTarget(_ t: String) -> (String, String, Int?) {
        var rest = t.replacingOccurrences(of: "ssh://", with: "")
        var user = ""
        if let at = rest.lastIndex(of: "@") { user = String(rest[..<at]); rest = String(rest[rest.index(after: at)...]) }
        if let c = rest.lastIndex(of: ":"), !rest.contains("]"), rest.filter({ $0 == ":" }).count == 1, let p = Int(rest[rest.index(after: c)...]) {
            return (user, String(rest[..<c]), p)
        }
        return (user, rest, nil)
    }

    // MARK: Ansible

    struct AnsibleHost { var name: String; var groups: [String]; var vars: [String: String] }

    static func ansible(url: URL) -> Result {
        let base = url.deletingPathExtension().lastPathComponent
        var hosts: [AnsibleHost]
        if let viaCLI = ansibleInventoryCLI(url) { hosts = viaCLI }
        else if let text = try? String(contentsOf: url, encoding: .utf8) {
            let ext = url.pathExtension.lowercased()
            let looksYAML = ext == "yml" || ext == "yaml" || text.split(separator: "\n").contains { $0.hasSuffix(":") && !$0.hasPrefix("[") }
            hosts = looksYAML ? ansibleYAML(text) : ansibleINI(text)
        } else { hosts = [] }
        return sessions(fromAnsible: hosts, root: ["Ansible", base])
    }

    static func sessions(fromAnsible hosts: [AnsibleHost], root: [String]) -> Result {
        var r = Result()
        var merged: [String: AnsibleHost] = [:]
        var order: [String] = []
        for h in hosts {
            if var m = merged[h.name] {
                m.groups += h.groups.filter { !m.groups.contains($0) }
                m.vars.merge(h.vars) { a, _ in a }
                merged[h.name] = m
            } else { merged[h.name] = h; order.append(h.name) }
        }
        for name in order {
            guard let h = merged[name] else { continue }
            let v = h.vars
            let conn = v["ansible_connection"]?.lowercased() ?? "ssh"
            guard conn == "ssh" || conn == "paramiko" || conn == "smart" || conn == "winrm" || conn == "psrp" else { continue }
            let isWindows = conn == "winrm" || conn == "psrp"
            let host = v["ansible_host"] ?? v["ansible_ssh_host"] ?? name
            var s = Session(name: name, kind: isWindows ? .rdp : .ssh, host: host,
                            port: isWindows ? 3389 : (Int(v["ansible_port"] ?? v["ansible_ssh_port"] ?? "") ?? 22),
                            username: v["ansible_user"] ?? v["ansible_ssh_user"] ?? "")
            if let key = v["ansible_ssh_private_key_file"] ?? v["ansible_private_key_file"] { s.keyPath = key }
            let group = h.groups.first { $0 != "all" && $0 != "ungrouped" }
            s.folder = root + (group.map { [$0] } ?? [])
            s.tags = h.groups.filter { $0 != "all" && $0 != "ungrouped" }
            r.sessions.append(s)
            if !r.folders.contains(s.folder) { r.folders.append(s.folder) }
        }
        if r.folders.isEmpty { r.folders = [root] }
        return r
    }

    /// `ansible-inventory --list` handles every format (plugins, dynamic scripts, vars files) when Ansible is installed.
    static func ansibleInventoryCLI(_ url: URL) -> [AnsibleHost]? {
        guard let tool = ExternalSecrets.toolPath("ansible-inventory") else { return nil }
        let out = runSync(tool, ["-i", url.path, "--list"], timeout: 60)
        guard out.status == 0, let obj = try? JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any] else { return nil }
        return ansibleJSON(obj)
    }

    static func ansibleJSON(_ obj: [String: Any]) -> [AnsibleHost] {
        let hostvars = (obj["_meta"] as? [String: Any])?["hostvars"] as? [String: [String: Any]] ?? [:]
        var groupsOf: [String: [String]] = [:]
        var order: [String] = []
        for (group, value) in obj.sorted(by: { $0.key < $1.key }) where group != "_meta" {
            for h in (value as? [String: Any])?["hosts"] as? [String] ?? [] {
                if groupsOf[h] == nil { order.append(h) }
                groupsOf[h, default: []].append(group)
            }
        }
        for h in hostvars.keys.sorted() where groupsOf[h] == nil { order.append(h); groupsOf[h] = [] }
        return order.map { h in
            let vars = (hostvars[h] ?? [:]).compactMapValues { v -> String? in
                if let s = v as? String { return s }
                if let n = v as? NSNumber { return n.stringValue }
                return nil
            }
            return AnsibleHost(name: h, groups: groupsOf[h] ?? [], vars: vars)
        }
    }

    static func ansibleINI(_ text: String) -> [AnsibleHost] {
        var out: [AnsibleHost] = []
        var group = "ungrouped", skip = false
        var groupVars: [String: [String: String]] = [:]
        var section = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast())
                let parts = section.split(separator: ":")
                group = String(parts.first ?? "")
                skip = parts.count > 1   // :children and :vars aren't hosts
                continue
            }
            if section.hasSuffix(":vars") {
                let kv = line.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { groupVars[group, default: [:]][kv[0].trimmingCharacters(in: .whitespaces)] = kv[1].trimmingCharacters(in: .whitespaces) }
                continue
            }
            if skip { continue }
            let fields = shellSplit(line)
            guard let name = fields.first else { continue }
            var vars: [String: String] = [:]
            for f in fields.dropFirst() {
                let kv = f.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { vars[String(kv[0])] = String(kv[1]) }
            }
            // host[01:03] ranges
            for h in expandRange(name) { out.append(AnsibleHost(name: h, groups: [group], vars: vars)) }
        }
        return out.map { h in
            var h = h
            for g in h.groups { h.vars.merge(groupVars[g] ?? [:]) { a, _ in a } }
            return h
        }
    }

    /// Indentation-based reader for the usual YAML inventory shape (groups → hosts / children → host vars).
    static func ansibleYAML(_ text: String) -> [AnsibleHost] {
        var out: [AnsibleHost] = []
        var stack: [(indent: Int, key: String)] = []
        var current: Int?   // index into out for the host being filled
        var hostIndent = -1
        for raw in text.split(whereSeparator: \.isNewline) {
            let s = String(raw)
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed == "---" { continue }
            let indent = s.prefix { $0 == " " }.count
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            if current != nil, indent <= hostIndent { current = nil }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if let i = current, indent > hostIndent {
                if !value.isEmpty { out[i].vars[key] = value }
                continue
            }
            if stack.last?.key == "hosts" {
                let group = stack.dropLast().last { $0.key != "children" && $0.key != "hosts" }?.key ?? "ungrouped"
                for h in expandRange(key) { out.append(AnsibleHost(name: h, groups: [group], vars: [:])) }
                current = out.count - 1; hostIndent = indent
                continue
            }
            if value.isEmpty { stack.append((indent, key)) }
        }
        return out
    }

    /// "web[01:03].example.com" → web01, web02, web03.
    static func expandRange(_ name: String) -> [String] {
        guard let open = name.firstIndex(of: "["), let close = name.firstIndex(of: "]"), open < close else { return [name] }
        let inner = name[name.index(after: open)..<close].split(separator: ":")
        guard inner.count == 2, let a = Int(inner[0]), let b = Int(inner[1]), a <= b, b - a < 1000 else { return [name] }
        let width = inner[0].count
        let pre = name[..<open], post = name[name.index(after: close)...]
        return (a...b).map { pre + String(format: "%0\(width)d", $0) + post }
    }

    static func shellSplit(_ line: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?
        for c in line {
            if let q = quote { if c == q { quote = nil } else { cur.append(c) } }
            else if c == "\"" || c == "'" { quote = c }
            else if c == " " || c == "\t" { if !cur.isEmpty { out.append(cur); cur = "" } }
            else { cur.append(c) }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // MARK: Terraform

    /// A .tfstate file, `terraform show -json` output, or a folder holding terraform.tfstate.
    static func terraform(url: URL) -> Result {
        var file = url
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            file = url.appendingPathComponent("terraform.tfstate")
            if !FileManager.default.fileExists(atPath: file.path), let tf = ExternalSecrets.toolPath("terraform") {
                // Remote state: ask terraform itself (read-only).
                let out = runSync(tf, ["-chdir=\(url.path)", "show", "-json"], timeout: 120)
                guard out.status == 0 else { return Result(note: "terraform show failed: \(out.stderr.prefix(200))") }
                return terraform(json: Data(out.stdout.utf8), name: url.lastPathComponent)
            }
        }
        guard let data = try? Data(contentsOf: file) else { return Result(note: "Couldn't read \(file.path).") }
        let name = isDir.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        return terraform(json: data, name: name)
    }

    static func terraform(json data: Data, name: String) -> Result {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Result(note: "Not a Terraform state file.")
        }
        var found: [(type: String, name: String, attrs: [String: Any])] = []
        // State file v4: resources[].instances[].attributes
        for r in obj["resources"] as? [[String: Any]] ?? [] where (r["mode"] as? String ?? "managed") == "managed" {
            let type = r["type"] as? String ?? "", rname = r["name"] as? String ?? ""
            for (i, inst) in (r["instances"] as? [[String: Any]] ?? []).enumerated() {
                let key = inst["index_key"].map { "\($0)" } ?? (i > 0 ? "\(i)" : "")
                found.append((type, key.isEmpty ? rname : "\(rname)[\(key)]", inst["attributes"] as? [String: Any] ?? [:]))
            }
        }
        // terraform show -json: values.root_module(.child_modules)*.resources[].values
        func walk(_ m: [String: Any]?) {
            guard let m else { return }
            for r in m["resources"] as? [[String: Any]] ?? [] where (r["mode"] as? String ?? "managed") == "managed" {
                let idx = r["index"].map { "[\($0)]" } ?? ""
                found.append((r["type"] as? String ?? "", (r["name"] as? String ?? "") + idx, r["values"] as? [String: Any] ?? [:]))
            }
            for c in m["child_modules"] as? [[String: Any]] ?? [] { walk(c) }
        }
        walk((obj["values"] as? [String: Any])?["root_module"] as? [String: Any])

        var r = Result()
        let root = ["Terraform", name]
        for f in found {
            guard let (host, isWindows) = terraformHost(type: f.type, attrs: f.attrs) else { continue }
            let tags = f.attrs["tags"] as? [String: Any]
            let label = (tags?["Name"] as? String) ?? (f.attrs["name"] as? String) ?? f.name
            var s = Session(name: label, kind: isWindows ? .rdp : .ssh, host: host, port: isWindows ? 3389 : 22,
                            username: (f.attrs["admin_username"] as? String) ?? "")
            let cloud = f.type.split(separator: "_").first.map(String.init) ?? "other"
            s.folder = root + [cloud]
            s.tags = [cloud]
            if let id = f.attrs["id"] as? String, f.type == "aws_instance" { s.notes = "Terraform \(f.type).\(f.name) · \(id)" }
            else { s.notes = "Terraform \(f.type).\(f.name)" }
            r.sessions.append(s)
            if !r.folders.contains(s.folder) { r.folders.append(s.folder) }
        }
        if r.sessions.isEmpty { r.note = "No servers with an IP address were found in the state." }
        return r
    }

    /// Address for the common VM resources across clouds; public address first.
    static func terraformHost(type: String, attrs a: [String: Any]) -> (String, Bool)? {
        func str(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let isWindows = type.contains("windows") || (str("platform")?.lowercased() == "windows")
        switch type {
        case "aws_instance", "aws_lightsail_instance":
            if let h = str("public_ip") ?? str("public_dns") ?? str("private_ip") { return (h, isWindows) }
        case "google_compute_instance":
            let nics = a["network_interface"] as? [[String: Any]] ?? []
            let nat = (nics.first?["access_config"] as? [[String: Any]])?.first?["nat_ip"] as? String
            if let h = (nat?.isEmpty == false ? nat : nil) ?? (nics.first?["network_ip"] as? String) { return (h, isWindows) }
        case "azurerm_linux_virtual_machine", "azurerm_windows_virtual_machine", "azurerm_virtual_machine":
            if let h = str("public_ip_address") ?? str("private_ip_address") { return (h, isWindows) }
        case "azurerm_public_ip":
            return nil
        default:
            break
        }
        // Other providers: DigitalOcean, Hetzner, Linode, Vultr, OpenStack, Proxmox, vSphere …
        guard ["instance", "droplet", "server", "vm", "virtual_machine", "machine", "compute"].contains(where: type.contains) else { return nil }
        for k in ["ipv4_address", "public_ip", "ip_address", "access_ip_v4", "default_ip_address", "main_ip", "ipv4", "private_ip", "ipv4_address_private"] {
            if let h = str(k) { return (h, isWindows) }
        }
        return nil
    }

    /// Runs a read-only CLI and returns its exit status and output.
    static func runSync(_ exe: String, _ args: [String], timeout: TimeInterval) -> (status: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "", "couldn't start \(exe)") }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let errBox = LockedData()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { errBox.append(err.fileHandleForReading.readDataToEndOfFile()); g.leave() }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        g.wait(); p.waitUntilExit(); timer.cancel()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: errBox.value, as: UTF8.self))
    }

    // MARK: Adding

    /// Leaves out hosts already saved with the same address, user and port, then adds the rest.
    @MainActor
    static func add(_ r: Result) -> (added: Int, skipped: Int) {
        let existing = Set(SessionStore.shared.library.sessions.map { key($0) })
        var fresh: [Session] = [], dup = 0, seen = Set<String>()
        for s in r.sessions {
            let k = key(s)
            if existing.contains(k) || !seen.insert(k).inserted { dup += 1 } else { fresh.append(s) }
        }
        let folders = r.folders.filter { f in fresh.contains { $0.folder.starts(with: f) } }
        let (added, skipped) = SessionStore.shared.importSessions(fresh, folders: folders)
        return (added, skipped + dup)
    }

    private static func key(_ s: Session) -> String {
        "\(s.kind.rawValue)|\(s.host.lowercased())|\(s.username)|\(s.port)"
    }

    // MARK: UI

    @MainActor static func importSSHConfig() {
        let r = sshConfig()
        guard !r.sessions.isEmpty else {
            alert("SSH config import", "No hosts found in ~/.ssh/config (wildcard entries like Host * are not imported).")
            return
        }
        confirmAndAdd(r, title: "Import \(r.sessions.count) host\(r.sessions.count == 1 ? "" : "s") from ~/.ssh/config?")
    }

    @MainActor static func pickAnsible() {
        let p = NSOpenPanel()
        p.message = "Choose an Ansible inventory (INI or YAML; with Ansible installed any inventory works)"
        p.canChooseDirectories = false
        guard p.runModal() == .OK, let url = p.url else { return }
        let r = ansible(url: url)
        guard !r.sessions.isEmpty else { alert("Ansible import", "No hosts found in \(url.lastPathComponent)."); return }
        confirmAndAdd(r, title: "Import \(r.sessions.count) host\(r.sessions.count == 1 ? "" : "s") from \(url.lastPathComponent)?")
    }

    @MainActor static func pickTerraform() {
        let p = NSOpenPanel()
        p.message = "Choose a terraform.tfstate file, terraform show -json output, or a Terraform folder"
        p.canChooseDirectories = true
        guard p.runModal() == .OK, let url = p.url else { return }
        let r = terraform(url: url)
        guard !r.sessions.isEmpty else { alert("Terraform import", r.note.isEmpty ? "No servers found." : r.note); return }
        confirmAndAdd(r, title: "Import \(r.sessions.count) server\(r.sessions.count == 1 ? "" : "s") from Terraform?")
    }

    @MainActor private static func confirmAndAdd(_ r: Result, title: String) {
        let a = NSAlert()
        a.messageText = title
        let preview = r.sessions.prefix(12).map { "• \($0.name)  \($0.username.isEmpty ? "" : $0.username + "@")\($0.host)" }.joined(separator: "\n")
        a.informativeText = preview + (r.sessions.count > 12 ? "\n… and \(r.sessions.count - 12) more" : "")
            + "\n\nThey go into the “\(r.folders.first?.first ?? "Imported")” folder. Existing sessions are not changed, and hosts you already saved are skipped."
        a.addButton(withTitle: "Import"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let (added, skipped) = add(r)
        alert("Import finished", "Added \(added) session\(added == 1 ? "" : "s")." + (skipped > 0 ? " \(skipped) already existed." : ""))
    }

    @MainActor private static func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
}
