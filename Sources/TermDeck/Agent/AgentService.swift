import AppKit
import Darwin

/// Lets AI tools use TermDeck's sessions through MCP.
///
/// The AI tool starts `TermDeck --mcp` (the bridge, see MCPBridge). The bridge
/// forwards each tool call over a private Unix socket to this service in the
/// running app, which:
/// 1. accepts only peers that are the TermDeck executable (proc_pidpath);
/// 2. refuses everything while "AI agents" is off in Settings;
/// 3. hides sessions in blocked folders;
/// 4. classifies commands and asks the user in a TermDeck window when needed;
/// 5. runs commands over TermDeck's own ControlMaster connection, logging in
///    with the vault through the askpass broker, so the agent never sees a
///    password and no tab has to be open;
/// 6. records every call in the Activity Center.
final class AgentService: @unchecked Sendable {
    static let shared = AgentService()

    private var listenFD: Int32 = -1
    private(set) var socketPath = AgentSocket.path

    /// Replaced by self-tests: runs a script on a session.
    nonisolated(unsafe) var executor: (Session, String, TimeInterval) async throws -> AgentExec.Result = { s, script, t in
        try await AgentExec.run(s, script: script, timeout: t)
    }
    /// Replaced by self-tests: the saved sessions.
    nonisolated(unsafe) var sessionSource: (@MainActor () -> [Session])?
    /// Replaced by self-tests: asks the user. Returns the decision.
    nonisolated(unsafe) var approver: @MainActor (AgentApprovalRequest) async -> AgentApprovalDecision = { req in
        await AgentApprovals.shared.ask(req)
    }

    // MARK: Server

    func start() {
        guard listenFD < 0 else { return }
        socketPath = AgentSocket.path
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        guard ok == 0, listen(fd, 16) == 0 else { close(fd); return }
        chmod(socketPath, 0o600)
        listenFD = fd
        Thread.detachNewThread { [weak self] in
            while let self, self.listenFD >= 0 {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue } else { break } }
                Thread.detachNewThread { self.serve(c) }
            }
        }
    }

    func stop() {
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        unlink(socketPath)
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        guard let pid = Self.peerPID(fd), Self.isTermDeck(pid) else {
            Self.write(fd, ["error": "denied: only RohaXterm's own MCP bridge may connect"], lock: NSLock())
            return
        }
        let host = Self.hostApp(of: pid)
        // Grants belong to this bridge process (one AI conversation), not to a name it claims.
        let identity = "\(pid)@\(Self.startTime(pid))"
        let writeLock = NSLock()
        DispatchQueue.main.async { AgentStatus.shared.connected(+1) }
        defer { DispatchQueue.main.async { AgentStatus.shared.connected(-1) } }
        let reader = LineReader(fd: fd)
        while let line = reader.next() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let id = obj["id"] as? String ?? ""
            let tool = obj["tool"] as? String ?? ""
            let args = obj["args"] as? [String: Any] ?? [:]
            let client = AgentClient(name: obj["client"] as? String ?? "AI tool", host: host, identity: identity)
            Task { @MainActor in
                let result = await self.call(tool, args: args, client: client)
                var reply: [String: Any] = ["id": id, "content": result.content, "isError": result.isError]
                if tool == "hello" { reply["enabled"] = AgentPolicy.current.enabled }
                Self.write(fd, reply, lock: writeLock)
            }
        }
    }

    // MARK: Dispatch

    @MainActor
    func call(_ tool: String, args: [String: Any], client: AgentClient) async -> AgentResult {
        if tool == "hello" { return .text("ok") }
        let policy = AgentPolicy.current
        guard policy.enabled else {
            return .error("RohaXterm's AI agent access is turned off. Ask the user to turn it on in RohaXterm → Settings → AI Agents.")
        }
        guard AgentTools.names.contains(tool) else { return .error("Unknown tool \(tool).") }
        AgentStatus.shared.touch(client)
        switch tool {
        case "list_sessions": return listSessions(args["query"] as? String, policy: policy)
        case "run_command": return await runCommand(args, client: client, policy: policy)
        case "read_file": return await readFile(args, client: client, policy: policy)
        case "list_tabs": return listTabs(policy: policy)
        case "open_tab": return await openTab(args, client: client, policy: policy)
        case "read_terminal": return readTerminal(args, policy: policy)
        case "screenshot_terminal": return screenshot(args, policy: policy)
        case "send_to_terminal": return await sendToTerminal(args, client: client, policy: policy)
        default: return .error("Unknown tool \(tool).")
        }
    }

    // MARK: Sessions

    @MainActor
    func visibleSessions(_ policy: AgentPolicy) -> [Session] {
        (sessionSource?() ?? SessionStore.shared.library.sessions).filter { $0.kind == .ssh && policy.allows($0) }
    }

    /// Finds a session by id, exact name, user@host or host; ambiguity is an error.
    @MainActor
    func resolve(_ ref: String?, policy: AgentPolicy) -> Result<Session, AgentResult> {
        let q = (ref ?? "").trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return .failure(.error("Missing session. Call list_sessions and pass the id.")) }
        let all = visibleSessions(policy)
        if let u = UUID(uuidString: q), let s = all.first(where: { $0.id == u }) { return .success(s) }
        let lower = q.lowercased()
        let tiers: [(Session) -> Bool] = [
            { $0.name.lowercased() == lower },
            { $0.subtitle.lowercased() == lower || "\($0.username)@\($0.host)".lowercased() == lower },
            { $0.host.lowercased() == lower },
        ]
        for t in tiers {
            let m = all.filter(t)
            if m.count == 1 { return .success(m[0]) }
            if m.count > 1 {
                return .failure(.error("“\(q)” matches \(m.count) sessions; use an id:\n" + m.prefix(10).map(Self.line).joined(separator: "\n")))
            }
        }
        if let u = UUID(uuidString: q), (sessionSource?() ?? SessionStore.shared.library.sessions).contains(where: { $0.id == u }) {
            return .failure(.error("That session is in a folder the user has blocked for AI agents."))
        }
        return .failure(.error("No session matches “\(q)”. Call list_sessions to see what is available."))
    }

    static func line(_ s: Session) -> String {
        let folder = s.folder.map(FolderLabel.clean).joined(separator: " / ")
        return "\(s.id.uuidString) | \(s.name.isEmpty ? s.subtitle : s.name) | \(s.username.isEmpty ? "" : s.username + "@")\(s.host):\(s.port)"
            + (folder.isEmpty ? "" : " | \(folder)")
    }

    @MainActor
    private func listSessions(_ query: String?, policy: AgentPolicy) -> AgentResult {
        var list = visibleSessions(policy)
        if let q = query?.lowercased().trimmingCharacters(in: .whitespaces), !q.isEmpty {
            list = list.filter { s in
                ([s.name, s.host, s.username, s.subtitle] + s.folder + s.tags).contains { $0.lowercased().contains(q) }
            }
        }
        list.sort { ($0.folder + [$0.name]).lexicographicallyPrecedes($1.folder + [$1.name]) }
        let open = Set(WindowRegistry.all.flatMap(\.tabs).filter { $0.status.isLive }.map(\.session.id))
        let rows = list.prefix(400).map { s -> [String: Any] in
            var r: [String: Any] = [
                "id": s.id.uuidString, "name": s.name.isEmpty ? s.subtitle : s.name,
                "target": "\(s.username.isEmpty ? "" : s.username + "@")\(s.host):\(s.port)",
                "folder": s.folder.map(FolderLabel.clean).joined(separator: " / "),
                "tab_open": open.contains(s.id),
            ]
            if !s.tags.isEmpty { r["tags"] = s.tags }
            if !s.jumpHost.isEmpty { r["via_jump_host"] = s.jumpHost }
            if let vpn = VPNMonitor.requiredVPN(for: s.folder) { r["needs_vpn"] = vpn.tag }
            return r
        }
        var text = Self.json(["count": list.count, "sessions": rows])
        if list.count > 400 { text += "\n(\(list.count - 400) more; narrow with query)" }
        if !policy.blockedFolders.isEmpty { text += "\nSome folders are hidden from AI agents by the user." }
        return .text(text)
    }

    // MARK: Commands

    @MainActor
    private func runCommand(_ args: [String: Any], client: AgentClient, policy: AgentPolicy) async -> AgentResult {
        let s: Session
        switch resolve(args["session"] as? String, policy: policy) { case .success(let x): s = x; case .failure(let e): return e }
        let command = (args["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .error("Missing command.") }
        let timeout = TimeInterval(min(900, max(1, (args["timeout_seconds"] as? Int) ?? 60)))
        if let denied = await approve(command: command, kind: .command, session: s, client: client, policy: policy) { return denied }
        return await execute(s, script: command, timeout: timeout, client: client, title: command)
    }

    @MainActor
    private func readFile(_ args: [String: Any], client: AgentClient, policy: AgentPolicy) async -> AgentResult {
        let s: Session
        switch resolve(args["session"] as? String, policy: policy) { case .success(let x): s = x; case .failure(let e): return e }
        let path = (args["path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !path.contains("\n") else { return .error("Missing path.") }
        let maxBytes = min(1_048_576, max(1, (args["max_bytes"] as? Int) ?? 65536))
        let fromStart = args["from_start"] as? Bool ?? false
        let quoted = path.hasPrefix("~/") ? "\"$HOME\"/" + SSHCommand.shellQuote(String(path.dropFirst(2))) : SSHCommand.shellQuote(path)
        guard path.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return .error("Invalid path.") }
        // Regular files only: never /dev/zero, FIFOs or sockets.
        let script = "f=\(quoted); if [ ! -f \"$f\" ] || [ ! -r \"$f\" ]; then echo \"cannot read $f (not a readable regular file)\" >&2; exit 2; fi; "
            + "size=$(wc -c < \"$f\" | tr -d ' '); echo \"# $f ($size bytes)\"; \(fromStart ? "head" : "tail") -c \(maxBytes) -- \"$f\""
        // Reading is read-only, but "ask" mode asks for everything and credentials always ask.
        if policy.mode == .ask || CommandClassifier.touchesSecrets(path) {
            if let denied = await approve(command: "cat \(path)", kind: .read, session: s, client: client, policy: policy, forceAsk: true) { return denied }
        }
        return await execute(s, script: script, timeout: 60, client: client, title: "read \(path)")
    }

    @MainActor
    private func execute(_ s: Session, script: String, timeout: TimeInterval, client: AgentClient, title: String) async -> AgentResult {
        let started = Date()
        AgentStatus.shared.begin(client, session: s, command: title)
        defer { AgentStatus.shared.end() }
        do {
            let r = try await executor(s, script, timeout)
            let dur = Date().timeIntervalSince(started)
            Activity.log(.ai, "agent-run", "\(client.label) ran “\(Self.short(Self.redacted(title)))”", session: s,
                         detail: "exit \(r.timedOut ? "timeout" : String(r.code)) · \(String(format: "%.1f", dur))s\n\(Self.redacted(title))",
                         status: r.code == 0 && !r.timedOut ? .ok : .failed, duration: dur)
            var text = "exit_code: \(r.timedOut ? "timeout after \(Int(timeout))s" : String(r.code))\n"
            text += "--- stdout ---\n" + r.out
            if !r.err.isEmpty { text += (r.out.hasSuffix("\n") || r.out.isEmpty ? "" : "\n") + "--- stderr ---\n" + r.err }
            if r.truncated { text += "\n[output truncated: only the last \(AgentExec.cap / 1024) KB of each stream are shown]" }
            return .text(text)
        } catch {
            Activity.log(.ai, "agent-run", "\(client.label) could not run “\(Self.short(Self.redacted(title)))”", session: s,
                         detail: error.localizedDescription, status: .failed)
            return .error("Could not run on \(s.name): \(error.localizedDescription)")
        }
    }

    // MARK: Approval

    /// nil = go ahead; otherwise the error to return.
    @MainActor
    private func approve(command: String, kind: AgentApprovalRequest.Kind, session s: Session, client: AgentClient, policy: AgentPolicy,
                         forceAsk: Bool = false) async -> AgentResult? {
        let grantKey = "\(client.label)|\(s.id)|\(kind)|\(client.identity)"
        var decision = policy.decide(command: command, grant: AgentStatus.shared.hasGrant(grantKey))
        if forceAsk && decision == .run { decision = .ask }
        if decision == .run { return nil }
        let req = AgentApprovalRequest(kind: kind, client: client, session: s, command: command,
                                       findings: CommandSafety.findings(in: command).map(\.label),
                                       destructive: decision == .askDestructive)
        let answer = await approver(req)
        switch answer {
        case .allowOnce: return nil
        case .allowForSession:
            AgentStatus.shared.grant(grantKey, minutes: 30)
            return nil
        case .deny, .timedOut:
            Activity.log(.ai, "agent-denied", "Denied \(client.label): “\(Self.short(Self.redacted(command)))”", session: s,
                         detail: answer == .timedOut ? "No answer within 3 minutes" : "Denied by the user", status: .info)
            return .error(answer == .timedOut
                          ? "The user did not approve this within 3 minutes, so it was not run."
                          : "The user denied this in RohaXterm. It was not run. Do not retry; ask the user how to proceed.")
        }
    }

    // MARK: Tabs

    @MainActor
    private func liveTabs(_ policy: AgentPolicy) -> [(WindowModel, TabItem)] {
        WindowRegistry.all.flatMap { m in m.tabs.map { (m, $0) } }.filter { $0.1.session.kind == .ssh && policy.allows($0.1.session) && $0.1.hasTerminal }
    }

    @MainActor
    private func listTabs(policy: AgentPolicy) -> AgentResult {
        let rows = liveTabs(policy).map { m, t -> [String: Any] in
            let st: String = {
                switch t.status { case .idle: "idle"; case .connecting: "connecting"; case .connected: "connected"
                case .ended(let c): "ended" + (c.map { " (\($0))" } ?? "") }
            }()
            return ["tab": t.id.uuidString, "title": Self.clean(t.title), "session_id": t.session.id.uuidString,
                    "target": t.session.subtitle, "status": st, "in_front": m.activeID == t.id]
        }
        return .text(Self.json(["tabs": rows]))
    }

    @MainActor
    private func findTab(_ ref: String?, policy: AgentPolicy) -> Result<TabItem, AgentResult> {
        let q = (ref ?? "").trimmingCharacters(in: .whitespaces)
        let tabs = liveTabs(policy).map(\.1)
        if let u = UUID(uuidString: q) {
            if let t = tabs.first(where: { $0.id == u }) { return .success(t) }
            if let t = tabs.first(where: { $0.session.id == u && $0.status.isLive }) ?? tabs.first(where: { $0.session.id == u }) { return .success(t) }
        }
        let m = tabs.filter { $0.title.lowercased() == q.lowercased() || $0.session.name.lowercased() == q.lowercased() }
        if let t = m.first(where: { $0.status.isLive }) ?? m.first { return .success(t) }
        return .failure(.error("No open tab matches “\(q)”. Call list_tabs, or open_tab first."))
    }

    @MainActor
    private func openTab(_ args: [String: Any], client: AgentClient, policy: AgentPolicy) async -> AgentResult {
        let s: Session
        switch resolve(args["session"] as? String, policy: policy) { case .success(let x): s = x; case .failure(let e): return e }
        if policy.mode == .ask, let denied = await approve(command: "Open an interactive terminal tab (logs in with your saved credentials)",
                                                           kind: .openTab, session: s, client: client, policy: policy, forceAsk: true) { return denied }
        guard let window = WindowRegistry.all.first else {
            return .error("No RohaXterm window is open.")
        }
        window.open(s)
        Activity.log(.ai, "agent-open-tab", "\(client.label) opened a tab for \(s.name)", session: s, status: .info)
        guard let tab = window.tabs.last else { return .error("Could not open the tab.") }
        return .text(Self.json(["tab": tab.id.uuidString, "title": tab.title, "status": "connecting",
                                "note": "Wait a few seconds, then use read_terminal to see the login result."]))
    }

    @MainActor
    private func readTerminal(_ args: [String: Any], policy: AgentPolicy) -> AgentResult {
        let t: TabItem
        switch findTab(args["tab"] as? String, policy: policy) { case .success(let x): t = x; case .failure(let e): return e }
        let n = min(5000, max(1, (args["lines"] as? Int) ?? 200))
        var lines = t.allText().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return .text("# \(Self.clean(t.title)) — last \(min(n, lines.count)) of \(lines.count) lines\n" + lines.suffix(n).joined(separator: "\n"))
    }

    @MainActor
    private func screenshot(_ args: [String: Any], policy: AgentPolicy) -> AgentResult {
        let t: TabItem
        switch findTab(args["tab"] as? String, policy: policy) { case .success(let x): t = x; case .failure(let e): return e }
        if let raw = args["highlights"] as? [[String: Any]], !raw.isEmpty {
            let hs = raw.compactMap { h -> AnnotationSpec.Highlight? in
                guard let text = h["text"] as? String else { return nil }
                return .init(text: text, label: h["label"] as? String, color: h["color"] as? String)
            }
            let spec = AnnotationSpec(title: args["title"] as? String, highlights: hs)
            let rows = Int(t.terminal?.getWindowSize().ws_row ?? 40)
            guard let out = TerminalAnnotator.render(lines: t.allText().components(separatedBy: "\n"), screenRows: rows, spec: spec,
                                                     theme: t.theme, font: t.terminal?.font) else {
                return .error("None of the highlight texts were found in that terminal. Copy them exactly from read_terminal output.")
            }
            var content: [[String: Any]] = [["type": "image", "data": out.image.data.base64EncodedString(), "mimeType": out.image.mediaType]]
            content.append(["type": "text", "text": "Annotated screenshot of \(t.title)" + (out.missing.isEmpty ? "" : ". Not found: " + out.missing.joined(separator: ", "))])
            return AgentResult(content: content, isError: false)
        }
        guard let v = t.terminal, v.bounds.width > 10, v.bounds.height > 10,
              let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else {
            return .error("That tab is not on screen, so it can't be captured. Use read_terminal instead.")
        }
        v.cacheDisplay(in: v.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return .error("Could not encode the screenshot.") }
        return AgentResult(content: [
            ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"],
            ["type": "text", "text": "Screenshot of \(t.title)"],
        ], isError: false)
    }

    @MainActor
    private func sendToTerminal(_ args: [String: Any], client: AgentClient, policy: AgentPolicy) async -> AgentResult {
        let t: TabItem
        switch findTab(args["tab"] as? String, policy: policy) { case .success(let x): t = x; case .failure(let e): return e }
        guard t.status == .connected else { return .error("That tab is not connected.") }
        let text = args["text"] as? String ?? ""
        let enter = args["press_enter"] as? Bool ?? true
        guard !text.isEmpty || enter else { return .error("Nothing to send.") }
        // Plain text only: no escape sequences, Ctrl keys or bracketed-paste markers.
        guard text.unicodeScalars.allSatisfy({ ($0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value)) || $0 == "\n" || $0 == "\t" }) else {
            return .error("Only printable text can be typed (no escape sequences or control keys).")
        }
        // The classifier can't tell what program is reading the keys (a shell, mysql, a password
        // prompt…), so typing always asks unless the user trusts this client fully.
        if let denied = await approve(command: text, kind: .keystrokes, session: t.session, client: client, policy: policy,
                                      forceAsk: policy.mode != .trusted) { return denied }
        guard let p = TerminalInjector.payload(text, bracketed: true, execute: enter) else { return .error("Could not type that text.") }
        // Approved for this one tab: never fan out to MultiExec peers.
        guard case .connected = t.status else { return .error("That tab is not connected.") }
        t.sendTextToThisTabOnly(p)
        Activity.log(.ai, "agent-type", "\(client.label) typed into \(Self.clean(t.title))", session: t.session, detail: Self.redacted(text), status: .info)
        return .text("Sent. Use read_terminal to see the result.")
    }

    // MARK: Helpers

    /// Commands are stored in the Activity history; keep passwords and tokens out of it.
    static func redacted(_ s: String) -> String { Redactor().redact(s).text }

    static func short(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ⏎ ")
        return one.count > 80 ? String(one.prefix(77)) + "…" : one
    }

    static func json(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func write(_ fd: Int32, _ obj: [String: Any], lock: NSLock) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        d.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }

    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, 0, 0x002, &pid, &len) == 0, pid > 0 else { return nil }
        return pid
    }

    /// Process start time, so a reused pid never inherits a grant.
    static func startTime(_ pid: pid_t) -> UInt64 {
        var info = proc_bsdinfo()
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return n == Int32(MemoryLayout<proc_bsdinfo>.size) ? info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec : 0
    }

    /// Text from servers/clients shown to the user or the agent: no control or bidi characters, bounded length.
    static func clean(_ s: String, max: Int = 80) -> String {
        let t = String(String.UnicodeScalarView(s.unicodeScalars.filter { sc in
            !(sc.value < 0x20 || (0x7F...0x9F).contains(sc.value) || (0x200B...0x200F).contains(sc.value)
              || (0x202A...0x202E).contains(sc.value) || (0x2066...0x2069).contains(sc.value) || sc.value == 0xFEFF)
        }))
        return t.count > max ? String(t.prefix(max - 1)) + "…" : t
    }

    static func isTermDeck(_ pid: pid_t) -> Bool {
        guard let mine = Bundle.main.executablePath.map({ ($0 as NSString).resolvingSymlinksInPath }),
              let theirs = AskPassBroker.executablePath(pid).map({ ($0 as NSString).resolvingSymlinksInPath }) else { return false }
        return mine == theirs
    }

    /// The app that started the bridge, from the real process tree (not from
    /// what the client claims): "Claude Code", "Visual Studio Code", …
    static func hostApp(of pid: pid_t) -> String {
        var cur = pid
        var names: [String] = []
        for _ in 0..<12 {
            guard let p = AskPassBroker.parentPID(cur), p > 1 else { break }
            if let path = AskPassBroker.executablePath(p) { names.append(path) }
            cur = p
        }
        for path in names {
            let l = path.lowercased()
            if l.contains("visual studio code") || l.hasSuffix("/code helper") || l.contains("/code helper (") { return "VS Code" }
            if l.contains("cursor.app") { return "Cursor" }
            if l.contains("windsurf") { return "Windsurf" }
            if l.contains("/claude.app/") { return "Claude Desktop" }
            if l.contains("zed.app") { return "Zed" }
        }
        for path in names {
            let name = (path as NSString).lastPathComponent.lowercased()
            if name == "claude" || path.contains("/claude/versions/") || path.contains("claude-code") { return "Claude Code" }
        }
        for path in names {
            let l = path.lowercased()
            if l.contains("terminal.app") { return "Terminal" }
            if l.contains("iterm") { return "iTerm" }
            if l.contains("tabby") { return "Tabby" }
            if l.contains("termdeck.app") || l.contains("rohaxterm.app") { return "RohaXterm" }
        }
        return names.first.map { ($0 as NSString).lastPathComponent } ?? "unknown"
    }
}

struct AgentResult: Error, @unchecked Sendable {
    var content: [[String: Any]]
    var isError: Bool
    static func text(_ t: String) -> AgentResult { AgentResult(content: [["type": "text", "text": t]], isError: false) }
    static func error(_ t: String) -> AgentResult { AgentResult(content: [["type": "text", "text": t]], isError: true) }
    var text: String { content.compactMap { $0["text"] as? String }.joined(separator: "\n") }
}

/// Who is calling: the MCP client's own name plus the app it really runs under.
struct AgentClient: Hashable {
    var name: String
    var host: String
    /// The bridge process (pid + start time). Grants are keyed by this, never by the label.
    var identity: String = ""
    var label: String {
        let name = AgentService.clean(self.name, max: 40)
        let pretty: String = {
            let l = name.lowercased()
            if l.contains("claude-code") || l == "claude code" { return "Claude Code" }
            if l.contains("claude-ai") || l.contains("claude desktop") { return "Claude Desktop" }
            if l.contains("visual studio code") || l == "vscode" { return "VS Code" }
            if l.contains("cursor") { return "Cursor" }
            return name.isEmpty ? "AI tool" : name
        }()
        if host == "unknown" || host.isEmpty || host == pretty { return pretty }
        return "\(pretty) (\(host))"
    }
}

/// Reads newline-delimited messages from a socket.
final class LineReader {
    private let fd: Int32
    private var buf = Data()
    init(fd: Int32) { self.fd = fd }
    func next() -> String? {
        while true {
            if let i = buf.firstIndex(of: 0x0A) {
                let line = buf[buf.startIndex..<i]
                buf.removeSubrange(buf.startIndex...i)
                if line.isEmpty { continue }
                return String(decoding: line, as: UTF8.self)
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buf.append(contentsOf: chunk[0..<n])
            if buf.count > 32 * 1024 * 1024 { return nil }
        }
    }
}

// MARK: - Execution

enum AgentExec {
    struct Result { var code: Int32; var out: String; var err: String; var timedOut: Bool; var truncated: Bool }
    static let cap = 256 * 1024

    enum Failure: LocalizedError {
        case login(String), notSSH
        var errorDescription: String? {
            switch self {
            case .login(let m): "Could not log in: \(m)"
            case .notSSH: "Only SSH sessions can run commands."
            }
        }
    }

    /// Runs `script` over the session's master connection, logging in first if needed.
    static func run(_ s: Session, script: String, timeout: TimeInterval) async throws -> Result {
        guard s.kind == .ssh else { throw Failure.notSSH }
        let env = SSHCommand.environment(for: s)
        let check = await process(SSHCommand.ssh, SSHCommand.checkArgs(s), env: env, stdin: nil, timeout: 10)
        if check.code != 0 {
            let m = await process(SSHCommand.ssh, SSHCommand.masterArgs(s), env: env, stdin: nil, timeout: 60)
            if m.code != 0 || m.timedOut {
                let msg = m.timedOut ? "timed out connecting to \(s.host)" : m.err.trimmingCharacters(in: .whitespacesAndNewlines)
                throw Failure.login(msg.isEmpty ? "ssh exited with \(m.code)" : msg)
            }
        }
        // A server-side timeout too, so a hung command doesn't keep running on the server after we give up.
        let t = Int(timeout.rounded(.up))
        let wrapped = "if command -v timeout >/dev/null 2>&1; then exec timeout -k 5 \(t) sh -s; else exec sh -s; fi"
        return await process(SSHCommand.ssh, SSHCommand.muxExecArgs(s, remote: ["sh", "-c", SSHCommand.shellQuote(wrapped)]),
                             env: SSHCommand.muxEnvironment(), stdin: script + "\n", timeout: timeout + 5)
    }

    static func process(_ exe: String, _ args: [String], env: [String: String], stdin: String?, timeout: TimeInterval) async -> Result {
        await withCheckedContinuation { (cont: CheckedContinuation<Result, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = env
            let out = Pipe(), err = Pipe(), inp = Pipe()
            p.standardOutput = out; p.standardError = err; p.standardInput = inp
            let o = LockedData(), e = LockedData()
            let group = DispatchGroup()
            for (pipe, store) in [(out, o), (err, e)] {
                group.enter()
                pipe.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { store.append(d, keepingLast: cap * 2) }
                }
            }
            let timedOut = LockedFlag()
            p.terminationHandler = { proc in
                // `ssh -f` leaves the master holding the pipes; don't wait forever for EOF.
                _ = group.wait(timeout: .now() + 2)
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                let (od, ot) = tail(o.value), (ed, et) = tail(e.value)
                cont.resume(returning: Result(code: proc.terminationStatus, out: od, err: ed, timedOut: timedOut.value, truncated: ot || et))
            }
            do {
                try p.run()
                if let stdin { inp.fileHandleForWriting.writeQuietly(Data(stdin.utf8)) }
                try? inp.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if p.isRunning { timedOut.set(); p.terminate() }
                }
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: Result(code: -1, out: "", err: error.localizedDescription, timedOut: false, truncated: false))
            }
        }
    }

    private static func tail(_ d: Data) -> (String, Bool) {
        if d.count <= cap { return (String(decoding: d, as: UTF8.self), false) }
        return (String(decoding: d.suffix(cap), as: UTF8.self), true)
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
}
