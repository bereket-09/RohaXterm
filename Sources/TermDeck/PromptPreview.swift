import AppKit
import SwiftUI

/// `TermDeck --render-prompts <dir>`: writes PNGs of the auth prompts (design check).
enum PromptPreview {
    @MainActor static func run(_ dir: String) -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let base = AuthPromptContext(sessionID: nil, sessionName: "SDP 1 - APP01", symbol: "server.rack", color: "blue",
                                     account: "admin@192.0.2.61", prompt: "admin@192.0.2.61's password:", allowSave: true)
        var retry = base; retry.retry = true
        var hk = base; hk.kind = .hostKey
        hk.prompt = "The authenticity of host '198.51.100.234 (198.51.100.234)' can't be established.\nED25519 key fingerprint is SHA256:Xq3nTqV1example0FingerprintNotReal0000000AbC.\nThis key is not known by any other names.\nAre you sure you want to continue connecting (yes/no/[fingerprint])?"
        var shots: [(String, AnyView, NSAppearance.Name)] = [
            ("password-dark", AnyView(SecretPromptView(ctx: base) { _ in }), .darkAqua),
            ("password-light", AnyView(SecretPromptView(ctx: base) { _ in }), .aqua),
            ("password-retry", AnyView(SecretPromptView(ctx: retry) { _ in }), .darkAqua),
            ("hostkey", AnyView(HostKeyPromptView(ctx: hk) { _ in }), .darkAqua),
        ]
        let fm = RemoteFilesModel(session: Session(name: "x", kind: .ssh, host: "h", port: 22, username: "ubuntu"), tab: nil)
        fm.path = "/home/ubuntu"
        fm.entries = [
            RemoteEntry(name: "bin", isDirectory: true, isLink: false, size: 4096, permissions: "drwxr-xr-x", owner: "ubuntu", modified: "Jun 11 13:09"),
            RemoteEntry(name: "git-untracked-backup-20261007", isDirectory: true, isLink: false, size: 4096, permissions: "drwxr-xr-x", owner: "ubuntu", modified: "Oct  7 17:12"),
            RemoteEntry(name: "logs", isDirectory: true, isLink: false, size: 4096, permissions: "drwxr-xr-x", owner: "ubuntu", modified: "Jun 11 13:09"),
            RemoteEntry(name: "set-cloudfront-key.sh", isDirectory: false, isLink: false, size: 1200, permissions: "-rwxr-xr-x", owner: "ubuntu", modified: "Aug  3 16:12"),
            RemoteEntry(name: "shop-staging-5_13_2026.dump", isDirectory: false, isLink: false, size: 5_700_000, permissions: "-rw-r--r--", owner: "ubuntu", modified: "May 13  2026"),
        ]
        shots.append(("files-narrow", AnyView(FileBrowserView(model: fm).frame(width: 240, height: 230)), .darkAqua))
        shots.append(("files-wide", AnyView(FileBrowserView(model: fm).frame(width: 420, height: 230)), .darkAqua))
        var sess = Session(name: "Staging API", kind: .ssh, host: "203.0.113.93", port: 22, username: "ubuntu")
        sess.folder = ["Acme"]
        var evs = [
            Activity.event(.connection, "connect", "Connected to Staging API", session: sess, detail: "ubuntu@203.0.113.93 · login took 1.4s"),
            Activity.event(.file, "upload", "Uploaded app.jar", session: sess, bytes: 5_700_000),
            Activity.event(.connection, "fail", "Failed to connect to Branch DC1", detail: "root@192.0.2.61 · exit 255\nssh: connect to host 192.0.2.61 port 22: Operation timed out", status: .failed),
            Activity.event(.connection, "close", "Closed Staging API", session: sess, duration: 3725),
            Activity.event(.terminal, "docker-logs", "Opened logs for container shop-api-1", session: sess, status: .info),
            Activity.event(.admin, "session-edit", "Edited session Staging API", session: sess, detail: "port: 22 → 2222", status: .info),
        ]
        evs[1].ticket = "OPS-248"; evs[1].note = "hotfix"
        let list = AnyView(VStack(spacing: 0) { ForEach(Array(evs.enumerated()), id: \.offset) { i, e in ActivityRow(event: e, selected: i == 1) } }
            .frame(width: 620).background(DS.panel))
        shots.append(("activity-rows", list, .darkAqua))
        shots.append(("activity-rows-light", list, .aqua))
        shots.append(("activity-inspector", AnyView(ActivityInspector(event: evs[2]).frame(width: 300, height: 460).background(DS.panel)), .darkAqua))
        let wm = WindowModel()
        shots.append(("copilot-dark", AnyView(CopilotPanel(window: wm).frame(width: 320, height: 620).background(DS.panel)), .darkAqua))
        shots.append(("copilot-light", AnyView(CopilotPanel(window: wm).frame(width: 320, height: 620).background(DS.panel)), .aqua))
        do {
            var s = Session(name: "DRA - DRA-DC01", kind: .ssh, host: "192.0.2.103", port: 22, username: "ops"); s.folder = ["Example Telco", "PROD DC1"]
            let r1 = AgentApprovalRequest(kind: .command, client: AgentClient(name: "claude-code", host: "VS Code"), session: s,
                                          command: "mkdir -p /srv/dra/releases && cp app.jar /srv/dra/releases/", findings: [], destructive: false)
            let r2 = AgentApprovalRequest(kind: .command, client: AgentClient(name: "claude-code", host: "Claude Code"), session: s,
                                          command: "sudo systemctl restart dra-backend", findings: CommandSafety.findings(in: "sudo systemctl restart dra-backend").map(\.label), destructive: true)
            shots.append(("agent-approval", AnyView(AgentApprovalView(req: r1, timeout: 180) { _ in }), .darkAqua))
            shots.append(("agent-approval-destructive", AnyView(AgentApprovalView(req: r2, timeout: 180) { _ in }), .aqua))
            shots.append(("agent-settings", AnyView(AgentSettingsView().frame(width: 680, height: 900)), .darkAqua))
        }
        do {
            let keys = OSLogo.all.keys.sorted()
            let grid = AnyView(VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(stride(from: 0, to: keys.count, by: 6)), id: \.self) { i in
                    HStack(spacing: 14) {
                        ForEach(keys[i..<min(i + 6, keys.count)], id: \.self) { k in
                            HStack(spacing: 6) {
                                SessionBadge(symbol: "terminal", color: k == "debian" ? "red" : "", size: 20, os: k)
                                Text(OSLogo.all[k]!.name).font(.system(size: 11)).frame(width: 84, alignment: .leading)
                            }
                        }
                    }
                }
                HStack(spacing: 6) { SessionBadge(symbol: "terminal", color: "red", size: 20); Text("unknown OS").font(.system(size: 11)) }
            }.padding(12).background(DS.panel))
            shots.append(("os-logos-dark", AnyView(grid.environment(\.colorScheme, .dark)), .darkAqua))
            shots.append(("os-logos-light", AnyView(grid.environment(\.colorScheme, .light)), .aqua))
        }
        shots.append(("ai-settings", AnyView(AISettingsView().frame(width: 680, height: 560)), .darkAqua))
        if let cust = SessionStore.shared.customerFolders.first(where: { $0.hasPrefix("Acme") }) ?? SessionStore.shared.customerFolders.first {
            shots.append(("customer-page", AnyView(CustomerPage(folder: cust, model: wm).frame(width: 1240, height: 820)), .darkAqua))
            shots.append(("customers-panel", AnyView(CustomersPanel(model: wm).frame(width: 290, height: 600).background(DS.panel)), .darkAqua))
        }
        let shell = AnyView(HStack(spacing: 0) {
            SidePanel(model: wm, openInNewWindow: { _ in }).frame(width: 280)
            Rectangle().fill(DS.hairline).frame(width: 1)
            VStack(spacing: 0) { TabStrip(model: wm, moveToNewWindow: { _ in }); HomeView(model: wm) }
        }.frame(width: 1280, height: 780))
        do {
            let tm = TelecomSelfTest.previewModel()
            let tab = TabItem(session: tm.session)
            shots.append(("telecom-dark", AnyView(TelecomPanel(model: tm, tab: tab, window: wm, expanded: ["smsc|SMPP server"]).frame(width: 300, height: 760).background(DS.panel)), .darkAqua))
            shots.append(("telecom-light", AnyView(TelecomPanel(model: tm, tab: tab, window: wm, expanded: ["smsc|SMPP server"]).frame(width: 300, height: 760).background(DS.panel)), .aqua))
        }
        shots.append(("shell-dark", shell, .darkAqua))
        shots.append(("shell-light", shell, .aqua))
        func renderAll() {
        for (name, view, appearance) in shots {
            let hv = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
            hv.appearance = NSAppearance(named: appearance)
            hv.frame.size = hv.fittingSize
            hv.layoutSubtreeIfNeeded()
            guard let rep = hv.bitmapImageRepForCachingDisplay(in: hv.bounds) else { continue }
            hv.cacheDisplay(in: hv.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        }
        renderAll()
        // A copilot with a conversation (rendered after the empty-state shots).
        let saved = Copilot.shared.conversation
        var conv = saved
        conv.messages = [
            AIMessage(role: .user, content: "can you see the server, what is it?", contextTitles: ["Tab", "Screen", "Docker"]),
            AIMessage(role: .assistant, content: """
            You're on **192.0.2.180**, running Debian GNU/Linux 13 (trixie).

            - **Uptime:** 95 days, 2 hours
            - **Load:** 0.09, 0.05, 0.01
            - **Memory:** 30% (4.7 of 15.9 GB)

            The terminal is idle at the prompt:

            ```bash
            ops@gw-01:~$
            ```

            To list the running containers:

            ```bash
            docker ps --format 'table {{.Names}}\t{{.Status}}'
            ```
            """),
        ]
        let shotImg: AIImage? = {
            let im = NSImage(size: NSSize(width: 1200, height: 700))
            im.lockFocus()
            NSColor(white: 0.12, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: 1200, height: 700).fill()
            ("ERROR  upstream timed out (110) while reading response header" as NSString).draw(at: NSPoint(x: 40, y: 500), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 28, weight: .regular), .foregroundColor: NSColor.systemRed])
            im.unlockFocus()
            return AIImage.make(from: im, name: "Grafana alert")
        }()
        if let img = shotImg {
            conv.messages[0].images = [img]
            Copilot.shared.pendingImages = [img, img]
        }
        Copilot.shared.conversation = conv
        shots = [
            ("copilot-chat-dark", AnyView(CopilotPanel(window: wm).frame(width: 360, height: 700).background(DS.panel)), .darkAqua),
            ("copilot-chat-light", AnyView(CopilotPanel(window: wm).frame(width: 360, height: 700).background(DS.panel)), .aqua),
        ]
        renderAll()
        Copilot.shared.pendingImages = []
        Copilot.shared.conversation = saved
        return 0
    }
}
