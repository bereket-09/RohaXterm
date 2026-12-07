import AppKit
import SwiftUI
import SwiftTerm

/// Terminal view that owns its process I/O: every byte from ssh or the shell
/// passes through TermDeck (keyword highlighting, raw session logging, activity)
/// before it is drawn. Also: select to copy, right-click paste, MultiExec.
final class TDTerminalView: TerminalView, TerminalViewDelegate, LocalProcessDelegate {
    weak var owner: TabItem?
    private(set) var process: LocalProcess!
    let highlighter = KeywordHighlighter()
    var promptDetector = PromptDirectoryDetector()
    /// The last output bytes, to see whether the shell is sitting at an empty prompt.
    private(set) var outputTail: [UInt8] = []
    var columns: Int { Int(getWindowSize().ws_col) }
    /// The last printed line, without escape sequences.
    var lastLine: String {
        var line = String(decoding: outputTail, as: UTF8.self)
        if let nl = line.lastIndex(where: { $0.isNewline }) { line = String(line[line.index(after: nl)...]) }
        return PromptDirectoryDetector.stripEscapes(line)
    }
    var logHandle: FileHandle?
    private var flushScheduled = false
    private var rulesRevision = -1

    override init(frame: CGRect) {
        super.init(frame: frame)
        terminalDelegate = self
        process = LocalProcess(delegate: self, dispatchQueue: .main)
        refreshHighlightRules()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Process

    func startProcess(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String? = nil) {
        process.startProcess(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        syncWindowSize()
    }

    func terminate() { process.terminate() }

    var isRunning: Bool { process?.running ?? false }

    private func syncWindowSize() {
        var ws = getWindowSize()
        _ = process.updateWindowSize(&ws)
    }

    func refreshHighlightRules() {
        MainActor.assumeIsolated {
            let hs = HighlightSettings.shared
            guard hs.revision != rulesRevision else { return }
            rulesRevision = hs.revision
            highlighter.rules = hs.compiled
        }
    }

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            // A full disk or removed log folder stops logging instead of crashing the app.
            if let h = logHandle, !h.writeQuietly(Data(slice)) { try? h.close(); logHandle = nil }
            refreshHighlightRules()
            highlighter.enabled = (owner?.highlightKeywords ?? true) && HighlightSettings.shared.enabled
            if let dir = promptDetector.feed(slice) { owner?.promptDirectoryChanged(dir) }
            outputTail.append(contentsOf: slice.suffix(512))
            if outputTail.count > 512 { outputTail.removeFirst(outputTail.count - 512) }
            let (out, held) = highlighter.process(slice)
            if !out.isEmpty { feed(byteArray: out[...]) }
            if held { scheduleFlush() }
            owner?.didReceive()
        }
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.flushScheduled = false
                let rest = self.highlighter.flush()
                if !rest.isEmpty { self.feed(byteArray: rest[...]) }
            }
        }
    }

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated {
            let rest = highlighter.flush()
            if !rest.isEmpty { feed(byteArray: rest[...]) }
            owner?.processTerminated(exitCode: exitCode)
        }
    }

    nonisolated func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated {
            feed(text: "\r\nCould not start: \(error)\r\n")
            owner?.processTerminated(exitCode: nil)
        }
    }

    nonisolated func getWindowSize() -> winsize {
        let d = terminalDimensions
        return winsize(ws_row: UInt16(max(1, d.rows)), ws_col: UInt16(max(1, d.cols)), ws_xpixel: 0, ws_ypixel: 0)
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard let owner else { process.send(data: data); return }
        if case .ended = owner.status {
            // "R" reconnects a closed session, like MobaXterm.
            if data.count == 1, data.first == UInt8(ascii: "r") || data.first == UInt8(ascii: "R") {
                owner.reconnect()
            }
            return
        }
        if CommandGuard.applies(to: owner.session), data.contains(13) || data.contains(10) {
            // Enter (or a paste with a newline): check what is about to run.
            let typed = data.count == 1 ? CommandGuard.typedCommand(fromPromptLine: lastLine) : String(decoding: data, as: UTF8.self)
            if !CommandGuard.risks(typed).isEmpty, !CommandGuard.allow(typed, in: owner, source: "command") {
                if data.count == 1 { process.send(data: ArraySlice([3])) }   // Ctrl-C clears the typed line
                return
            }
        }
        process.send(data: data)
        if let win = owner.window, win.broadcast, !owner.excludeFromBroadcast {
            for peer in win.broadcastTargets(from: owner) { peer.receiveBroadcast(data) }
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { syncWindowSize() }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { owner?.hostDirectoryChanged(directory) }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func selectionFinished(source: TerminalView) {
        if AppSettings.shared.copyOnSelect { copy(self) }
    }

    func bell(source: TerminalView, style: BellStyle) {
        if AppSettings.shared.bellSound { NSSound.beep() }
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        // OSC 52: a remote program setting the Mac clipboard (tmux/vim yank). On by default;
        // can be turned off in Settings. Capped at 1 MB.
        guard AppSettings.shared.allowRemoteClipboard, content.count <= 1_000_000 else { return }
        if let str = String(data: content, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }
    }

    // MARK: Mouse & appearance

    override func rightMouseDown(with event: NSEvent) {
        if AppSettings.shared.rightClickPaste && !event.modifierFlags.contains(.control) {
            window?.makeFirstResponder(self)
            paste(self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    func applySettings() {
        guard let owner else { return }
        let s = AppSettings.shared
        let t = owner.theme
        let base = owner.session.fontSize > 0 ? owner.session.fontSize : s.fontSize
        font = s.font(size: max(6, base + owner.fontDelta))
        nativeForegroundColor = t.foreground
        nativeBackgroundColor = t.background
        caretColor = t.cursor
        selectedTextBackgroundColor = t.selection
        selectedTextForegroundColor = t.foreground
        installColors(t.palette)
        optionAsMetaKey = s.optionAsMeta
        layer?.backgroundColor = t.background.cgColor
        (superview as? TerminalContainer)?.apply(theme: t, padding: s.terminalPadding)
    }
}

/// Pads the terminal and paints the gutter in the theme's background.
final class TerminalContainer: NSView {
    private var constraintsSet: [NSLayoutConstraint] = []
    let terminal: NSView

    init(terminal: NSView) {
        self.terminal = terminal
        super.init(frame: .zero)
        wantsLayer = true
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(theme: TerminalTheme, padding: Double) {
        layer?.backgroundColor = theme.background.cgColor
        NSLayoutConstraint.deactivate(constraintsSet)
        let p = CGFloat(padding)
        constraintsSet = [
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor, constant: p),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -max(2, p / 2)),
            terminal.topAnchor.constraint(equalTo: topAnchor, constant: max(2, p / 2)),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -max(2, p / 2)),
        ]
        NSLayoutConstraint.activate(constraintsSet)
    }
}

@MainActor
final class TabItem: NSObject, ObservableObject, Identifiable {
    enum Status: Equatable {
        case idle, connecting, connected, ended(Int32?)
        var isLive: Bool { self == .connecting || self == .connected }
    }

    let id = UUID()
    @Published var session: Session
    @Published var title: String
    @Published var status: Status = .idle {
        didSet {
            if session.kind == .rdp, status != oldValue { rdpStatusChanged() }
            if status != oldValue { LiveStatus.shared.refresh() }
        }
    }
    /// Directory reported by the remote shell through OSC 7.
    @Published var remoteDirectory: String?
    private var lastTerminalDirectory: String?
    /// New output arrived while the tab was in the background.
    @Published var hasActivity = false
    @Published var excludeFromBroadcast = false
    @Published var fontDelta: Double = 0
    @Published var logURL: URL?
    /// Quick-connect tab that is not saved yet.
    @Published var offerSave = false
    @Published var connectedAt: Date?
    /// Keyword highlighting for this tab (Terminal menu / tab menu toggle).
    @Published var highlightKeywords = true
    weak var window: WindowModel?

    private(set) var terminal: TDTerminalView?
    private(set) var files: RemoteFilesModel?
    private(set) var stats: ServerStatsModel?
    private(set) var docker: DockerModel?
    private(set) var telecom: TelecomModel?
    private(set) var cloud: CloudModel?
    /// Local shell tabs: `ssh` running in the shell, and the saved session it matches.
    enum LinkState: Equatable { case idle, connecting, up, failed }
    @Published private(set) var shellSSHTarget: String?
    @Published private(set) var linkedSession: Session?
    @Published private(set) var linkState: LinkState = .idle
    @Published private(set) var linkError: String?
    /// Shell aliases are typed at the first quiet prompt before this time.
    private var aliasDeadline: Date?
    private var aliasCheck: DispatchWorkItem?
    private var shellWatch: Timer?
    private var lastForeground: pid_t = 0
    private(set) var view: NSView!
    private var askpassToken: String?
    private var settingsObserver: NSObjectProtocol?
    private var userClosed = false
    /// RDP hooks (set by RDPTabView): clean disconnect on close, reconnect on demand.
    var rdpTeardown: (() -> Void)?
    var rdpReconnect: (() -> Void)?

    init(session: Session) {
        self.session = session
        self.title = session.name.isEmpty ? session.subtitle : session.name
        super.init()
        buildView()
    }

    var hasTerminal: Bool { terminal != nil }
    var theme: TerminalTheme { session.themeID.isEmpty ? AppSettings.shared.theme : TerminalTheme.named(session.themeID) }
    var isSaved: Bool { SessionStore.shared.session(session.id) != nil }

    private func buildView() {
        switch session.kind {
        case .ssh, .local, .ssm, .telnet:
            let tv = TDTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
            tv.owner = self
            let container = TerminalContainer(terminal: tv)
            terminal = tv
            view = container
            tv.applySettings()
            if session.kind == .ssh || session.kind == .ssm {
                cloud = CloudModel(session: session)
                cloud?.shouldPoll = { [weak self] in self?.status == .connected }
            }
            if session.kind == .ssh {
                files = RemoteFilesModel(session: session, tab: self)
                stats = ServerStatsModel(session: session)
                attachServerModels(session) { [weak self] in self?.status == .connected }
            }
            settingsObserver = NotificationCenter.default.addObserver(forName: AppSettings.didChange, object: nil, queue: .main) { [weak tv] _ in
                MainActor.assumeIsolated { tv?.applySettings() }
            }
        case .sftp:
            let model = RemoteFilesModel(session: session, tab: self)
            files = model
            view = NSHostingView(rootView: FileBrowserView(model: model, standalone: true))
        case .rdp:
            view = NSHostingView(rootView: RDPTabView(tab: self))
        case .vnc:
            view = NSHostingView(rootView: VNCTabView(tab: self))
        }
    }

    /// The session was edited while this tab is open. Name, colour and terminal settings apply at
    /// once. If the server or account changed, the side panels (files, stats, Docker, Telecom,
    /// cloud) are rebuilt for the new server so they never read a different machine than the
    /// terminal reconnects to. A standalone SFTP tab keeps its current server until reopened.
    func apply(edited saved: Session) {
        let moved = saved.endpoint != session.endpoint
        if moved, session.kind == .sftp || session.kind == .rdp || session.kind != saved.kind {
            var s = session
            s.name = saved.name; s.color = saved.color; s.icon = saved.icon; s.notes = saved.notes; s.tags = saved.tags
            session = s
        } else {
            session = saved
        }
        title = session.name.isEmpty ? session.subtitle : session.name
        offerSave = false
        terminal?.applySettings()
        guard moved, session.endpoint == saved.endpoint, session.kind == .ssh || session.kind == .ssm, linkedSession == nil else { return }
        files?.stop(); stats?.stop(); docker?.stop(); telecom?.stop(); cloud?.disappearAll()
        files = nil; stats = nil; docker = nil; telecom = nil
        cloud = CloudModel(session: session)
        cloud?.shouldPoll = { [weak self] in self?.status == .connected }
        if session.kind == .ssh {
            files = RemoteFilesModel(session: session, tab: self)
            stats = ServerStatsModel(session: session)
            attachServerModels(session) { [weak self] in self?.status == .connected }
        }
        objectWillChange.send()
        // The live terminal still shows the old server: say so until it reconnects.
        if status.isLive {
            terminal?.feed(text: "\r\n\u{1b}[33m— session edited: panels now read \(session.subtitle); reconnect this tab to match —\u{1b}[0m\r\n")
        }
    }

    /// Docker and Telecom readers for a server (this tab's own, or a Local shell's linked session).
    private func attachServerModels(_ s: Session, shouldPoll: @escaping () -> Bool) {
        docker = DockerModel(session: s)
        telecom = TelecomModel(session: s)
        docker?.shouldPoll = shouldPoll
        telecom?.shouldPoll = shouldPoll
        telecom?.containers = { [weak d = docker] in
            (d?.containers ?? []).map { ProductContainer(name: $0.name, image: $0.image, running: $0.isRunning, problem: $0.isProblem,
                          status: $0.status, ports: $0.ports, cpu: $0.cpu, mem: $0.mem, memPerc: $0.memPerc) }
        }
    }

    // MARK: Shell aliases

    private func armAliases() {
        let st = AppSettings.shared
        guard (session.kind == .ssh || session.kind == .ssm), st.shellAliasesEnabled, !session.noShellAliases,
              session.startupCommand.isEmpty, st.shellAliases.contains(where: { $0.enabled && $0.isValid }) else { aliasDeadline = nil; return }
        aliasDeadline = Date().addingTimeInterval(90)
    }

    /// Waits for the output to settle (the prompt is the last thing printed), then checks.
    private func scheduleAliasCheck() {
        aliasCheck?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.injectAliasesIfAtPrompt() } }
        aliasCheck = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func injectAliasesIfAtPrompt() {
        guard let deadline = aliasDeadline else { return }
        guard Date() < deadline, status == .connected, let tv = terminal else { aliasDeadline = nil; return }
        let line = tv.lastLine
        guard TabItem.isIdlePrompt(line) else { return }
        let x = line.count
        guard let probe = ShellAlias.injection(AppSettings.shared.shellAliases, echoLines: 1) else { aliasDeadline = nil; return }
        // The echoed command may wrap over several rows; the printf erases all of them.
        let rows = (x + probe.count) / max(20, tv.columns) + 1
        aliasDeadline = nil
        sendTextToThisTabOnly((ShellAlias.injection(AppSettings.shared.shellAliases, echoLines: rows) ?? probe) + "\r")
    }

    /// A shell prompt with nothing typed after it ("user@host:~$ ", "[root@db ~]# ", "host% ").
    static func isIdlePrompt(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last, "$#%".contains(last), trimmed.count >= 2, line.count - trimmed.count <= 2 else { return false }
        // "router#" or "switch01#" is a network appliance, not a shell: a root shell prompt names
        // a user, host or folder ("[root@db ~]#", "root@db:/srv#").
        if last == "#", !trimmed.contains(where: { "@~/[:".contains($0) }) { return false }
        // "45%" or "done 45%" is progress output, not a zsh prompt.
        if trimmed.range(of: #"(^|\s)\d+(\.\d+)?%$"#, options: .regularExpression) != nil { return false }
        let l = trimmed.lowercased()
        return !["password", "passphrase", "(yes/no", "login:", "verification", "otp"].contains { l.contains($0) }
    }

    // MARK: ssh typed in a Local shell

    /// Watches which program is in the foreground of a Local shell (a cheap syscall every 2 s).
    private func startShellWatch() {
        shellWatch?.invalidate()
        lastForeground = 0
        shellWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkForeground() }
        }
    }

    private func checkForeground() {
        guard let tv = terminal, tv.isRunning, let p = tv.process else { clearLink(); return }
        let fd = p.childfd
        guard fd >= 0 else { return }
        let fg = tcgetpgrp(fd)
        guard fg != lastForeground else { return }
        lastForeground = fg
        guard fg > 0, fg != p.shellPid, let argv = ShellLink.arguments(of: fg), let target = ShellLink.parse(argv) else {
            clearLink(); return
        }
        let typed = target.destination
        Task { [weak self] in
            let r = await ShellLink.resolve(target)
            guard let self, self.lastForeground == fg else { return }
            self.shellSSHTarget = (r.user.isEmpty ? "" : r.user + "@") + ShellLink.hostPart(typed) + (r.port == 22 ? "" : ":\(r.port)")
            let match = ShellLink.match(r, in: SessionStore.shared.library.sessions)
            guard match?.id != self.linkedSession?.id else { return }
            self.setLink(match)
        }
    }

    private func setLink(_ s: Session?) {
        docker?.stop(); telecom?.stop(); cloud?.disappearAll()
        docker = nil; telecom = nil; cloud = nil
        linkedSession = s
        linkState = .idle
        linkError = nil
        guard let s else { LiveStatus.shared.refresh(); return }
        attachServerModels(s) { [weak self] in self?.linkState == .up }
        cloud = CloudModel(session: s)
        cloud?.shouldPoll = { [weak self] in self?.linkState == .up }
        objectWillChange.send()
        if ShellLink.canConnectQuietly(s) { connectLink() }
    }

    private func clearLink() {
        guard shellSSHTarget != nil || linkedSession != nil else { return }
        shellSSHTarget = nil
        setLink(nil)
        objectWillChange.send()
    }

    /// Logs the linked saved session in through its own background master connection.
    func connectLink() {
        guard let s = linkedSession, linkState != .connecting else { return }
        linkState = .connecting
        Task { [weak self] in
            do {
                try await SFTPRunner(session: s).ensureMaster()
                guard let self, self.linkedSession?.id == s.id else { return }
                self.linkState = .up
                self.docker?.start(); self.telecom?.start(); self.cloud?.detectOnce()
            } catch {
                guard let self, self.linkedSession?.id == s.id else { return }
                self.linkState = .failed
                self.linkError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    func start() {
        let before = session.hooks.before.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !before.isEmpty, session.kind != .rdp, session.kind != .local else { startNow(); return }
        status = .connecting
        terminal?.feed(text: "\u{1b}[2m— running the before-connect hook —\u{1b}[0m\r\n")
        let s = session, id = connectionID
        Task { @MainActor [weak self] in
            let r = await HookRunner.run(before, session: s, event: "before", timeout: TimeInterval(max(5, s.hooks.timeout)))
            guard let self, self.connectionID == id, !self.userClosed else { return }
            if !r.output.isEmpty {
                self.terminal?.feed(text: r.output.replacingOccurrences(of: "\n", with: "\r\n") + (r.output.hasSuffix("\n") ? "" : "\r\n"))
            }
            if r.status == 0 {
                self.startNow()
            } else {
                self.terminal?.feed(text: "\u{1b}[31mThe before-connect hook " + (r.status.map { "exited with \($0)" } ?? "timed out")
                                    + ", so RohaXterm did not connect. Press R to try again.\u{1b}[0m\r\n")
                Activity.log(.connection, "hook-before", "Before-connect hook stopped \(s.name)", session: s,
                             detail: String(r.output.suffix(400)), status: .failed)
                self.status = .ended(r.status ?? 124)
            }
        }
    }

    private func startNow() {
        if session.kind != .rdp { beginAttempt() }
        status = .connecting
        userClosed = false
        SessionStore.shared.markUsed(session.id)
        switch session.kind {
        case .ssh:
            guard let tv = terminal else { return }
            let env = SSHCommand.environment(for: session)
            askpassToken = env["TERMDECK_ASKPASS_TOKEN"]
            launch(tv, exe: SSHCommand.ssh, args: SSHCommand.terminalArgs(session),
                   env: env.map { "\($0.key)=\($0.value)" }, execName: "ssh")
            status = .connected
            connectedAt = Date()
            files?.connectWhenReady()
            scheduleDockerDetect()
            armAliases()
            confirmWhenUp()
        case .ssm:
            guard let tv = terminal else { return }
            guard let aws = SSMCommand.aws else {
                tv.feed(text: "\u{1b}[31mThe AWS CLI isn't installed. Install it (and the Session Manager plugin) with:\r\n  brew install awscli session-manager-plugin\u{1b}[0m\r\n")
                status = .ended(127)
                return
            }
            armAliases()
            launch(tv, exe: aws, args: SSMCommand.terminalArgs(session),
                   env: SSMCommand.environment().map { "\($0.key)=\($0.value)" }, execName: "aws")
            status = .connected
            connectedAt = Date()
            // The session is up once it has survived the handshake (errors end it within seconds).
            let id = connectionID
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.connectionID == id, self.status == .connected else { return }
                self.markConnected()
                self.cloud?.detectOnce()
            }
        case .local:
            guard let tv = terminal else { return }
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            var env = ProcessInfo.processInfo.environment
            env["TERM"] = "xterm-256color"
            env["COLORTERM"] = "truecolor"
            env["TERM_PROGRAM"] = "TermDeck"
            for k in env.keys where k.hasPrefix("TERMDECK_") { env.removeValue(forKey: k) }
            launch(tv, exe: shell, args: ["-l"], env: env.map { "\($0.key)=\($0.value)" },
                   execName: "-" + (shell as NSString).lastPathComponent, cwd: NSHomeDirectory())
            status = .connected
            connectedAt = Date()
            startShellWatch()
        case .sftp:
            status = .connected
            connectedAt = Date()
            files?.connectWhenReady()
            confirmWhenUp()
        case .rdp:
            status = .idle
        case .telnet:
            guard let tv = terminal else { return }
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            var env = ProcessInfo.processInfo.environment
            env["TERM"] = "xterm-256color"
            for k in env.keys where k.hasPrefix("TERMDECK_") { env.removeValue(forKey: k) }
            launch(tv, exe: exe, args: ["--telnet", session.host, String(session.port > 0 ? session.port : 23)],
                   env: env.map { "\($0.key)=\($0.value)" }, execName: "telnet")
            status = .connected
            connectedAt = Date()
            let id = connectionID
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.connectionID == id, self.status == .connected else { return }
                self.markConnected()
            }
        case .vnc:
            if VNCLauncher.open(session) {
                status = .connected
                connectedAt = Date()
                markConnected()
            } else {
                status = .ended(1)
            }
        }
    }

    /// Starts background watching of Docker and Telecom once the login has had time to
    /// finish, so the sidebar, tab and rail stay current. Polls ride the tab's own
    /// connection and pause whenever it is down.
    private func scheduleDockerDetect() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.status == .connected else { return }
            self.docker?.start()
            self.telecom?.start()
            self.cloud?.detectOnce()
        }
    }

    func reconnect() {
        guard case .ended = status else { return }
        if session.kind == .rdp { rdpReconnect?(); return }
        terminal?.feed(text: "\r\n\u{1b}[2m— reconnecting —\u{1b}[0m\r\n")
        isReconnect = true
        start()
    }

    func terminate() {
        userClosed = true
        if session.kind != .rdp { logEnd(exitCode: nil, byUser: true) }
        rdpTeardown?()
        if let tv = terminal, status.isLive { tv.terminate() }
        files?.stop()
        stats?.stop()
        docker?.stop()
        telecom?.stop()
        cloud?.disappearAll()
        shellWatch?.invalidate(); shellWatch = nil
        stopLogging()
        if let t = askpassToken { AskPassBroker.shared.revoke(t) }
        if let o = settingsObserver { NotificationCenter.default.removeObserver(o) }
        status = .ended(nil)
    }

    func receiveBroadcast(_ data: ArraySlice<UInt8>) {
        guard status == .connected, let tv = terminal, tv.isRunning else { return }
        tv.process.send(data: data)
    }

    func didReceive() {
        if aliasDeadline != nil { scheduleAliasCheck() }
        if window?.activeID != id, !(window?.visibleTabIDs.contains(id) ?? false), !hasActivity { hasActivity = true }
    }

    // MARK: Terminal actions

    func focus() {
        hasActivity = false
        guard let tv = terminal else { return }
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
    }

    func clearScrollback() {
        guard let tv = terminal else { return }
        tv.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
        if status == .connected { tv.send(txt: "\u{0c}") }
    }

    func resetTerminal() {
        guard let tv = terminal else { return }
        tv.feed(text: "\u{1b}c")
        if status == .connected { tv.send(txt: "\u{0c}") }
    }

    func zoom(_ delta: Double) {
        fontDelta = delta == 0 ? 0 : max(-8, min(24, fontDelta + delta))
        terminal?.applySettings()
    }

    func find() {
        guard let tv = terminal else { return }
        let item = NSMenuItem()
        item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        tv.window?.makeFirstResponder(tv)
        tv.performFindPanelAction(item)
    }

    func allText() -> String {
        guard let tv = terminal else { return "" }
        tv.selectAll()
        let s = tv.getSelection() ?? ""
        tv.selectNone()
        return s
    }

    func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(allText(), forType: .string)
    }

    func saveOutput() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "\(title.replacingOccurrences(of: "/", with: "-")) \(Self.stamp()).txt"
        p.allowedContentTypes = [.plainText]
        guard p.runModal() == .OK, let url = p.url else { return }
        try? allText().write(to: url, atomically: true, encoding: .utf8)
    }

    func sendText(_ s: String) { terminal?.send(txt: s) }

    enum PanelSend { case sent, notConnected, busy }
    /// Types a panel's command plus Return into this tab only (never MultiExec peers), and only
    /// while the shell sits at an empty prompt: not into vim, a pager, a running command or
    /// half-typed text.
    func typeCommandAtPrompt(_ cmd: String) -> PanelSend {
        guard let tv = terminal, case .connected = status, confirmedAt != nil || session.kind == .local else { return .notConnected }
        guard TabItem.isIdlePrompt(tv.lastLine) else { return .busy }
        sendTextToThisTabOnly(cmd + "\r")
        return .sent
    }
    /// Types into this tab only, even while MultiExec is on (AI commands are approved for one target).
    func sendTextToThisTabOnly(_ s: String) {
        guard let t = terminal, case .connected = status else { return }
        t.process.send(data: ArraySlice(Array(s.utf8)))
    }

    // MARK: Logging
    //
    // Raw output is appended to ~/Library/Logs/TermDeck as it arrives, so
    // logging can be switched on and off at any time.

    static var logDir: URL {
        let d = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/TermDeck")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d
    }

    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }

    var isLogging: Bool { terminal?.logHandle != nil }

    func startLogging() {
        guard let tv = terminal, tv.logHandle == nil else { return }
        let url = Self.logDir.appendingPathComponent("\(title.replacingOccurrences(of: "/", with: "-")) \(Self.stamp()).log")
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        tv.logHandle = try? FileHandle(forWritingTo: url)
        logURL = tv.logHandle == nil ? nil : url
        if logURL != nil {
            Activity.log(.terminal, "log-start", "Started logging \(title) to a file", session: session, detail: url.path, status: .info)
        }
    }

    func stopLogging() {
        try? terminal?.logHandle?.close()
        terminal?.logHandle = nil
        logURL = nil
    }

    func toggleLogging() { isLogging ? stopLogging() : startLogging() }

    private func launch(_ tv: TDTerminalView, exe: String, args: [String], env: [String], execName: String, cwd: String? = nil) {
        if session.logOutput { startLogging() }
        tv.startProcess(executable: exe, args: args, environment: env, execName: execName, currentDirectory: cwd)
    }

    // MARK: Activity (connection history)

    private var connectionID = ""
    private var attemptAt: Date?
    private var confirmedAt: Date?
    private var endLogged = true
    private var isReconnect = false

    private var connectionDetail: String {
        var d = session.subtitle
        if !session.jumpHost.isEmpty { d += " via \(session.jumpUser.isEmpty ? "" : session.jumpUser + "@")\(session.jumpHost)" }
        return d
    }

    private func beginAttempt() {
        guard session.kind != .local else { return }
        connectionID = UUID().uuidString
        attemptAt = Date()
        confirmedAt = nil
        endLogged = false
    }

    /// SSH: the attempt counts as connected once the master connection answers
    /// `ssh -O check` (that is, authentication succeeded).
    private func confirmWhenUp() {
        let id = connectionID
        let s = session
        Task { [weak self] in
            for _ in 0..<180 {
                guard let self, self.connectionID == id, !self.endLogged else { return }
                if await SFTPRunner(session: s).masterIsUp() { self.markConnected(); return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func markConnected() {
        guard confirmedAt == nil, !endLogged, session.kind != .local else { return }
        confirmedAt = Date()
        if session.kind == .ssh {
            let s = session
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { OSDetect.run(s) }
        }
        let took = attemptAt.map { Date().timeIntervalSince($0) } ?? 0
        Activity.log(.connection, isReconnect ? "reconnect" : "connect",
                     "\(isReconnect ? "Reconnected to" : "Connected to") \(title)", session: session,
                     detail: connectionDetail + String(format: " · login took %.1fs", took), connectionID: connectionID)
        isReconnect = false
    }

    private func logEnd(exitCode: Int32?, byUser: Bool) {
        guard !endLogged, attemptAt != nil, session.kind != .local else { return }
        endLogged = true
        HookRunner.runAfter(session)
        if let c = confirmedAt {
            let dur = Date().timeIntervalSince(c)
            let dropped = !byUser && exitCode != nil && exitCode != 0
            Activity.log(.connection, byUser ? "close" : dropped ? "drop" : "disconnect",
                         byUser ? "Closed \(title)" : dropped ? "Connection to \(title) dropped" : "Disconnected from \(title)",
                         session: session,
                         detail: connectionDetail + (exitCode.map { " · exit \($0)" } ?? ""),
                         status: dropped ? .failed : .ok, duration: dur, connectionID: connectionID)
        } else if byUser {
            Activity.log(.connection, "cancel", "Cancelled connecting to \(title)", session: session,
                         detail: connectionDetail, status: .info, connectionID: connectionID)
        } else {
            Activity.log(.connection, "fail", "Failed to connect to \(title)", session: session,
                         detail: connectionDetail + (exitCode.map { " · exit \($0)" } ?? "") + failureReason(),
                         status: .failed, connectionID: connectionID)
        }
    }

    /// Last meaningful lines the terminal showed (ssh's error message).
    private func failureReason() -> String {
        guard terminal != nil else { return "" }
        let lines = allText().split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") && !$0.contains("reconnecting") }
        let tail = lines.suffix(3).joined(separator: "\n")
        return tail.isEmpty ? "" : "\n" + tail
    }

    private func rdpStatusChanged() {
        switch status {
        case .connecting:
            if endLogged || attemptAt == nil { beginAttempt() }
        case .connected:
            if attemptAt == nil || endLogged { beginAttempt() }
            markConnected()
        case .ended(let code):
            logEnd(exitCode: code == 1 ? 1 : 0, byUser: userClosed)
        case .idle:
            break
        }
    }

    // MARK: Terminal events

    func hostDirectoryChanged(_ directory: String?) {
        guard let directory else { return }
        // OSC 7 sends file://host/path
        let path = URL(string: directory)?.path ?? directory
        guard path.hasPrefix("/") else { return }
        terminalDirectoryChanged(path)
    }

    /// From the shell prompt ("user@host:/var/log$"), for servers whose shell doesn't send OSC 7.
    func promptDirectoryChanged(_ dir: String) {
        guard session.kind == .ssh else { return }
        // "~" and "~/x" are relative to the login folder, which is where sftp starts.
        let path: String
        if dir == "~" { path = files?.home ?? "" }
        else if dir.hasPrefix("~/") { path = files?.home.map { ($0 as NSString).appendingPathComponent(String(dir.dropFirst(2))) } ?? String(dir.dropFirst(2)) }
        else { path = dir }
        terminalDirectoryChanged(path)
    }

    private func terminalDirectoryChanged(_ path: String) {
        // The server controls this text (OSC 7 / prompt): no control characters, bounded length.
        guard path.count < 1024, path.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return }
        guard path != lastTerminalDirectory else { return }
        lastTerminalDirectory = path
        if path.hasPrefix("/") { remoteDirectory = path } else if let h = files?.home { remoteDirectory = path.isEmpty ? h : (h as NSString).appendingPathComponent(path) }
        files?.terminalDirectory = path
        if AppSettings.shared.sftpFollowsTerminal { files?.follow(path) }
    }

    func processTerminated(exitCode: Int32?) {
        logEnd(exitCode: exitCode, byUser: userClosed)
        stopLogging()
        status = .ended(exitCode)
        connectedAt = nil
        files?.reset()
        stats?.stop()
        if session.kind == .local { shellWatch?.invalidate(); shellWatch = nil; clearLink() }
        if let t = askpassToken { AskPassBroker.shared.revoke(t); askpassToken = nil }
        let code = exitCode.map { " (exit \($0))" } ?? ""
        terminal?.feed(text: "\r\n\u{1b}[33m■ Session ended\(code). Press R to reconnect, ⌘W to close.\u{1b}[0m\r\n")
        // Unexpected drop (255 = ssh connection error) → optional auto-reconnect.
        if session.kind == .ssh, !userClosed, exitCode == 255, AppSettings.shared.autoReconnect {
            terminal?.feed(text: "\u{1b}[2mReconnecting in 5 s…\u{1b}[0m\r\n")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, !self.userClosed, case .ended = self.status else { return }
                self.reconnect()
            }
        }
    }

}

enum SplitLayout: String, CaseIterable, Identifiable {
    case single, columns, rows, grid
    var id: String { rawValue }
    var panes: Int { switch self { case .single: 1; case .columns, .rows: 2; case .grid: 4 } }
    var label: String {
        switch self {
        case .single: "Single"
        case .columns: "2 Side by Side"
        case .rows: "2 Stacked"
        case .grid: "4 Grid"
        }
    }
    var symbol: String {
        switch self {
        case .single: "rectangle"
        case .columns: "rectangle.split.2x1"
        case .rows: "rectangle.split.1x2"
        case .grid: "rectangle.split.2x2"
        }
    }
}

/// One window's set of tabs.
@MainActor
final class WindowModel: ObservableObject {
    @Published var tabs: [TabItem] = [] { didSet { LiveStatus.shared.refresh() } }
    @Published var quickConnectFocus = 0
    /// nil = the Home tab.
    @Published var activeID: UUID?
    @Published var broadcast = false {
        didSet {
            guard broadcast != oldValue else { return }
            Activity.log(.terminal, broadcast ? "multiexec-on" : "multiexec-off",
                         broadcast ? "MultiExec turned on (\(broadcastScope.label))" : "MultiExec turned off",
                         detail: broadcast ? tabs.filter { !$0.excludeFromBroadcast && $0.hasTerminal }.map(\.title).joined(separator: ", ") : "",
                         status: .info)
        }
    }
    @Published var sidebarPane: SidebarPane = .sessions
    @Published var showSidebar = true
    /// The VPN connections popover under the header shield.
    @Published var showVPNPanel = false
    @Published var editing: Session?
    @Published var pendingClose: TabItem?
    @Published var layout: SplitLayout = .single
    @Published var focusMode = false
    /// Customer page shown in the main area while no tab is selected.
    @Published var customerPage: String?
    @Published var showShortcuts = false
    @Published var showPalette = false

    func openCustomer(_ folder: String) {
        customerPage = folder
        activeID = nil
    }

    /// AI chat shown in its own right-hand panel (when the setting says right).
    @Published var showAI = false

    /// Opens the AI chat where the user wants it.
    func revealAI() {
        if AppSettings.shared.aiOnRight { showAI = true } else { sidebarPane = .ai; showSidebar = true }
    }

    func toggleAI() {
        if AppSettings.shared.aiOnRight { showAI.toggle() }
        else if sidebarPane == .ai && showSidebar { showSidebar = false } else { sidebarPane = .ai; showSidebar = true }
    }
    @Published var broadcastScope: BroadcastScope = .visible

    /// Where MultiExec keystrokes go.
    enum BroadcastScope: String, CaseIterable, Identifiable {
        case visible, window, allWindows
        var id: String { rawValue }
        var label: String {
            switch self {
            case .visible: "Visible Panes"
            case .window: "All Tabs in This Window"
            case .allWindows: "All Tabs in All Windows"
            }
        }
    }

    /// Tabs that receive MultiExec input typed into `source`.
    func broadcastTargets(from source: TabItem) -> [TabItem] {
        let pool: [TabItem]
        switch broadcastScope {
        case .visible: pool = layout == .single ? tabs : visibleTabs
        case .window: pool = tabs
        case .allWindows: pool = WindowRegistry.all.flatMap(\.tabs)
        }
        return pool.filter { $0 !== source && !$0.excludeFromBroadcast && $0.hasTerminal }
    }

    enum PaneDirection { case left, right, up, down, next, previous }

    /// Moves focus between split panes (⌥⌘ + arrows, ⌥⌘] / ⌥⌘[).
    func focusPane(_ d: PaneDirection) {
        let vis = visibleTabs
        guard vis.count > 1, let a = active, let i = vis.firstIndex(where: { $0 === a }) else {
            if d == .next { selectRelative(1) } else if d == .previous { selectRelative(-1) }
            return
        }
        var j = i
        switch (layout, d) {
        case (_, .next): j = (i + 1) % vis.count
        case (_, .previous): j = (i - 1 + vis.count) % vis.count
        case (.columns, .left): j = 0
        case (.columns, .right): j = 1
        case (.rows, .up): j = 0
        case (.rows, .down): j = 1
        case (.grid, .left): j = i % 2 == 1 ? i - 1 : i
        case (.grid, .right): j = i % 2 == 0 && i + 1 < vis.count ? i + 1 : i
        case (.grid, .up): j = i >= 2 ? i - 2 : i
        case (.grid, .down): j = i + 2 < vis.count ? i + 2 : i
        default: break
        }
        if j != i { select(vis[j].id) }
    }

    enum SidebarPane: String, CaseIterable {
        case sessions = "Sessions", customers = "Customers", files = "Files", docker = "Docker", telecom = "Telecom", kube = "Kubernetes", aws = "AWS", ai = "AI", tunnels = "Tunnels", snippets = "Snippets"
        var symbol: String {
            switch self {
            case .customers: "building.2"
            case .ai: "sparkles"
            case .sessions: "rectangle.stack"
            case .files: "folder"
            case .docker: DockerWhale.symbolName
            case .telecom: "antenna.radiowaves.left.and.right"
            case .kube: "circle.hexagongrid"
            case .aws: "cloud"
            case .tunnels: "point.3.connected.trianglepath.dotted"
            case .snippets: "chevron.right.square"
            }
        }
    }

    var active: TabItem? { tabs.first { $0.id == activeID } }

    private var paneStart = 0

    /// Tabs shown in split panes. The window of tabs only moves when the
    /// active tab falls outside it, so clicking a pane never reshuffles.
    var visibleTabs: [TabItem] {
        guard let a = active else { return [] }
        guard layout != .single, tabs.count > 1 else { return [a] }
        let n = min(layout.panes, tabs.count)
        let i = tabs.firstIndex { $0 === a } ?? 0
        var start = min(paneStart, tabs.count - n)
        if i < start || i >= start + n { start = min(i, tabs.count - n) }
        DispatchQueue.main.async { [weak self] in self?.paneStart = start }
        return Array(tabs[start..<(start + n)])
    }

    var visibleTabIDs: Set<UUID> { Set(visibleTabs.map(\.id)) }

    func open(_ session: Session) {
        let tab = TabItem(session: session)
        if session.kind == .ssh, AppSettings.shared.offerSaveQuickConnect, !tab.isSaved { tab.offerSave = true }
        adopt(tab)
        tab.start()
    }

    func openLocal() {
        open(Session(name: "Local shell", kind: .local))
    }

    func adopt(_ tab: TabItem) {
        tab.window = self
        tabs.append(tab)
        select(tab.id)
    }

    func select(_ id: UUID?) {
        activeID = id
        active?.focus()
        syncSidebar()
    }

    func goHome() { activeID = nil; customerPage = nil; syncSidebar() }

    /// Files pane while an SSH tab is in front, otherwise Sessions.
    func syncSidebar() {
        guard AppSettings.shared.sidebarFollowsTab else { return }
        if let a = active, a.session.kind == .ssh {
            if sidebarPane == .sessions { sidebarPane = .files }
        } else if sidebarPane == .files {
            sidebarPane = .sessions
        }
    }

    func requestClose(_ tab: TabItem) {
        if AppSettings.shared.confirmCloseLive, tab.status == .connected, tab.hasTerminal {
            pendingClose = tab
        } else {
            close(tab)
        }
    }

    func close(_ tab: TabItem) {
        tab.terminate()
        remove(tab)
    }

    /// Removes a tab without ending its process (used to move it to another window).
    func remove(_ tab: TabItem) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: i)
        if activeID == tab.id {
            activeID = tabs.isEmpty ? nil : tabs[max(0, min(i, tabs.count - 1))].id
            active?.focus()
        }
        if tabs.count < 2 { layout = .single }
        syncSidebar()
    }

    func closeOthers(_ keep: TabItem) {
        let going = tabs.filter { $0 !== keep }
        guard Self.confirmClosing(going, action: "Close other tabs") else { return }
        for t in going { close(t) }
    }

    func closeToRight(_ tab: TabItem) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        let going = Array(tabs[(i + 1)...])
        guard Self.confirmClosing(going, action: "Close tabs to the right") else { return }
        for t in going { close(t) }
    }

    /// Asks before closing several tabs when any is still connected (Settings → "Ask before
    /// closing a connected tab"), or has an edited remote file that is not uploaded yet.
    static func confirmClosing(_ going: [TabItem], action: String) -> Bool {
        let live = going.filter { $0.status == .connected && $0.hasTerminal }
        let unsaved = going.flatMap { $0.files?.unsavedEdits ?? [] }
        guard (AppSettings.shared.confirmCloseLive && !live.isEmpty) || !unsaved.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = "\(action)?"
        var lines: [String] = []
        if !live.isEmpty {
            let names = live.prefix(5).map(\.title).joined(separator: ", ") + (live.count > 5 ? " …" : "")
            lines.append("\(live.count) connected session\(live.count == 1 ? "" : "s") will be closed: \(names)")
        }
        if !unsaved.isEmpty { lines.append("Edited files not uploaded yet: \(unsaved.joined(separator: ", ")). RohaXterm will try to upload them now.") }
        a.informativeText = lines.joined(separator: "\n\n")
        a.addButton(withTitle: "Close")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    func duplicate(_ tab: TabItem) { open(tab.session) }

    func selectRelative(_ delta: Int) {
        guard !tabs.isEmpty else { return }
        let i = tabs.firstIndex { $0.id == activeID } ?? 0
        select(tabs[(i + delta + tabs.count) % tabs.count].id)
    }

    func select(index: Int) {
        guard index < tabs.count else { return }
        select(tabs[index].id)
    }

    func closeAll() { for t in tabs { t.terminate() } ; tabs.removeAll() }
}

/// Hands a live tab from one window to a newly opened one.
@MainActor
enum TabTransfer {
    static var pending: [UUID: TabItem] = [:]
    static var pendingSessions: [UUID: Session] = [:]
}

/// A window can be opened empty, for a session, or to adopt a moved tab.
struct WindowRequest: Codable, Hashable {
    var token = UUID()
}

// MARK: - Hosting tab views (single or split)

/// Lays out 1, 2 or 4 tab views. Views live inside their TabItem, so switching
/// tabs or layouts never disconnects anything.
final class PaneGridView: NSView {
    var layoutMode: SplitLayout = .single
    var onActivate: ((Int) -> Void)?
    var lastFocused: UUID?
    private var panes: [PaneView] = []

    final class PaneView: NSView {
        let header = NSTextField(labelWithString: "")
        let inputToggle = NSButton(checkboxWithTitle: "MultiExec input", target: nil, action: nil)
        let dim = NSView()
        weak var tab: TabItem?
        var content: NSView?
        var active = false { didSet { needsDisplay = true; updateLayer() } }
        var showHeader = false { didSet { needsLayout = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            header.font = .systemFont(ofSize: 10.5, weight: .medium)
            header.textColor = .secondaryLabelColor
            header.lineBreakMode = .byTruncatingTail
            addSubview(header)
            inputToggle.font = .systemFont(ofSize: 10.5)
            inputToggle.controlSize = .mini
            inputToggle.target = self
            inputToggle.action = #selector(toggleInput)
            inputToggle.toolTip = "Uncheck to pause MultiExec for this pane"
            addSubview(inputToggle)
            dim.wantsLayer = true
            dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
            dim.isHidden = true
        }

        @objc private func toggleInput() {
            MainActor.assumeIsolated { tab?.excludeFromBroadcast = inputToggle.state == .off }
            showsInput(true)
        }

        func showsInput(_ broadcasting: Bool) {
            let excluded = MainActor.assumeIsolated { tab?.excludeFromBroadcast ?? false }
            inputToggle.isHidden = !(broadcasting && showHeader)
            inputToggle.state = excluded ? .off : .on
            let dimmed = broadcasting && excluded
            if dimmed, dim.superview == nil { addSubview(dim, positioned: .above, relativeTo: content) }
            dim.isHidden = !dimmed
            needsLayout = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.borderWidth = showHeader ? 1 : 0
            layer?.borderColor = (active ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
            layer?.backgroundColor = DS.canvasNS.cgColor
            header.textColor = active ? .labelColor : .secondaryLabelColor
        }
        override func layout() {
            super.layout()
            let h: CGFloat = showHeader ? 20 : 0
            header.isHidden = !showHeader
            header.frame = NSRect(x: 8, y: bounds.height - h + 3, width: bounds.width - 16, height: 14)
            content?.frame = NSRect(x: showHeader ? 1 : 0, y: showHeader ? 1 : 0,
                                    width: bounds.width - (showHeader ? 2 : 0), height: bounds.height - h - (showHeader ? 1 : 0))
            inputToggle.sizeToFit()
            inputToggle.frame.origin = NSPoint(x: bounds.width - inputToggle.frame.width - 8, y: bounds.height - h + 2)
            header.frame.size.width = bounds.width - 16 - (inputToggle.isHidden ? 0 : inputToggle.frame.width + 8)
            dim.frame = content?.frame ?? bounds
        }
    }

    override var isFlipped: Bool { false }

    func show(_ tabs: [TabItem], activeIndex: Int, broadcasting: Bool) {
        let views = MainActor.assumeIsolated { tabs.map { ($0.view!, $0.title) } }
        show(views, activeIndex: activeIndex)
        for (i, p) in panes.enumerated() where i < tabs.count {
            p.tab = tabs[i]
            p.showsInput(broadcasting)
        }
    }

    func show(_ views: [(NSView, String)], activeIndex: Int) {
        while panes.count < views.count {
            let p = PaneView()
            let rec = NSClickGestureRecognizer(target: self, action: #selector(clicked(_:)))
            rec.delaysPrimaryMouseButtonEvents = false
            p.addGestureRecognizer(rec)
            addSubview(p)
            panes.append(p)
        }
        while panes.count > views.count { panes.removeLast().removeFromSuperview() }
        for (i, (v, title)) in views.enumerated() {
            let p = panes[i]
            if p.content !== v {
                p.content?.removeFromSuperview()
                v.removeFromSuperview()
                v.translatesAutoresizingMaskIntoConstraints = true
                v.autoresizingMask = []
                p.addSubview(v)
                p.content = v
            }
            p.header.stringValue = title
            p.showHeader = views.count > 1
            p.active = i == activeIndex
            p.needsLayout = true
        }
        needsLayout = true
    }

    @objc private func clicked(_ r: NSGestureRecognizer) {
        if let p = r.view as? PaneView, let i = panes.firstIndex(of: p) { onActivate?(i) }
    }

    override func layout() {
        super.layout()
        let b = bounds, g: CGFloat = 3
        let n = panes.count
        var frames: [NSRect] = []
        switch (layoutMode, n) {
        case (_, 0): break
        case (_, 1): frames = [b]
        case (.rows, _):
            let h = (b.height - g) / 2
            frames = [NSRect(x: 0, y: h + g, width: b.width, height: h), NSRect(x: 0, y: 0, width: b.width, height: h)]
        case (.grid, _) where n > 2:
            let w = (b.width - g) / 2, h = (b.height - g) / 2
            frames = [NSRect(x: 0, y: h + g, width: w, height: h), NSRect(x: w + g, y: h + g, width: w, height: h),
                      NSRect(x: 0, y: 0, width: w, height: h), NSRect(x: w + g, y: 0, width: w, height: h)]
        default:
            let w = (b.width - g) / 2
            frames = [NSRect(x: 0, y: 0, width: w, height: b.height), NSRect(x: w + g, y: 0, width: w, height: b.height)]
        }
        for (i, p) in panes.enumerated() where i < frames.count { p.frame = frames[i] }
    }
}

struct TabHost: NSViewRepresentable {
    let tabs: [TabItem]
    let activeID: UUID?
    let layout: SplitLayout
    var broadcasting = false
    /// Changes when any pane's MultiExec exclusion changes, to refresh checkboxes.
    var exclusionKey = ""
    var onActivate: (TabItem) -> Void = { _ in }

    func makeNSView(context: Context) -> PaneGridView {
        let v = PaneGridView()
        v.wantsLayer = true
        v.layer?.backgroundColor = DS.canvasNS.cgColor
        return v
    }

    func updateNSView(_ grid: PaneGridView, context: Context) {
        grid.layoutMode = layout
        grid.onActivate = { i in if i < tabs.count { onActivate(tabs[i]) } }
        grid.show(tabs, activeIndex: tabs.firstIndex { $0.id == activeID } ?? 0, broadcasting: broadcasting)
        if grid.lastFocused != activeID {
            grid.lastFocused = activeID
            tabs.first { $0.id == activeID }?.focus()
        }
    }
}


/// Finds the working directory in a bash-style prompt at the end of terminal output
/// ("user@host:/var/log$ ", "root@db:~# "). Used when the shell doesn't send OSC 7.
struct PromptDirectoryDetector {
    private var tail: [UInt8] = []
    private var last: String?
    private static let prompt = try! NSRegularExpression(pattern: #"(?:^|[\s\]\)])[A-Za-z0-9._-]+@[A-Za-z0-9._-]+:(~|~/[^\s$#]*|/[^\s$#]*)\s?[$#]\s?$"#)

    /// Returns the directory when a prompt showing a new one has just been printed.
    mutating func feed(_ bytes: ArraySlice<UInt8>) -> String? {
        tail.append(contentsOf: bytes.suffix(1024))
        if tail.count > 1024 { tail.removeFirst(tail.count - 1024) }
        // The prompt is the last line, after the shell finished printing.
        guard let endsAt = tail.lastIndex(where: { $0 != 0x20 }), [0x24, 0x23].contains(tail[endsAt]) else { return nil }
        var line = String(decoding: tail, as: UTF8.self)
        if let nl = line.lastIndex(where: { $0.isNewline }) { line = String(line[line.index(after: nl)...]) }
        line = Self.stripEscapes(line)
        let ns = line as NSString
        guard let m = Self.prompt.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let dir = ns.substring(with: m.range(at: 1))
        guard dir != last else { return nil }
        last = dir
        return dir
    }

    static func stripEscapes(_ s: String) -> String {
        // CSI sequences, OSC sequences (title etc.), and lone control characters.
        var out = s.replacingOccurrences(of: #"\x{1B}\][^\x{07}\x{1B}]*(\x{07}|\x{1B}\\)"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\x{1B}[()][A-Za-z0-9]|\x{1B}[=>]"#, with: "", options: .regularExpression)
        return out.filter { !($0.asciiValue.map { $0 < 0x20 } ?? false) }
    }
}
