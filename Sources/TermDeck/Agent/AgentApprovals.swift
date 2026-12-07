import AppKit
import SwiftUI

struct AgentApprovalRequest: Identifiable {
    enum Kind { case command, read, keystrokes, openTab }
    let id = UUID()
    var kind: Kind
    var client: AgentClient
    var session: Session
    var command: String
    var findings: [String]
    var destructive: Bool
}

enum AgentApprovalDecision { case allowOnce, allowForSession, deny, timedOut }

/// Live state for Settings and the toolbar: connected bridges, what is running, temporary grants.
@MainActor
final class AgentStatus: ObservableObject {
    static let shared = AgentStatus()
    @Published private(set) var bridges = 0
    @Published private(set) var lastClient: String?
    @Published private(set) var lastSeen: Date?
    @Published private(set) var running: (client: String, session: String, command: String)?
    @Published private(set) var grants: [String: Date] = [:]

    func connected(_ delta: Int) { bridges = max(0, bridges + delta) }
    func touch(_ c: AgentClient) { lastClient = c.label; lastSeen = Date() }
    func begin(_ c: AgentClient, session: Session, command: String) { running = (c.label, session.name, command) }
    func end() { running = nil }

    func hasGrant(_ key: String) -> Bool {
        guard let until = grants[key] else { return false }
        if until < Date() { grants[key] = nil; return false }
        return true
    }
    func grant(_ key: String, minutes: Int) { grants[key] = Date().addingTimeInterval(TimeInterval(minutes * 60)) }
    func revokeAll() { grants = [:] }
    var activeGrants: [(client: String, sessionID: String, until: Date)] {
        grants.filter { $0.value > Date() }.map { k, v in
            let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
            return (parts.first ?? "", parts.count > 1 ? parts[1] : "", v)
        }.sorted { $0.until < $1.until }
    }
}

/// Shows one approval panel at a time, floating above every app, so the user
/// sees the request even while working in VS Code.
@MainActor
final class AgentApprovals {
    static let shared = AgentApprovals()
    private var queue: [(AgentApprovalRequest, CheckedContinuation<AgentApprovalDecision, Never>)] = []
    private var panel: NSPanel?
    private var current: UUID?
    static let timeout: TimeInterval = 180

    func ask(_ req: AgentApprovalRequest) async -> AgentApprovalDecision {
        // Flooding: never stack up more than a few requests from one AI conversation.
        if queue.filter({ $0.0.client.identity == req.client.identity }).count >= 3 { return .deny }
        return await withCheckedContinuation { cont in
            queue.append((req, cont))
            showNext()
        }
    }

    private func showNext() {
        guard panel == nil, let (req, _) = queue.first else { return }
        current = req.id
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                        styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView, .utilityWindow],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentApprovalView(req: req, timeout: Self.timeout) { [weak self] d in self?.finish(req.id, d) })
        p.contentView = host
        p.setContentSize(host.fittingSize)
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.maxY - p.frame.height - 60))
        }
        panel = p
        // Shown on top but NOT made key: a Return typed in another app must never approve it.
        p.becomesKeyOnlyIfNeeded = true
        p.orderFrontRegardless()
        NSApp.requestUserAttention(.informationalRequest)
        NSSound(named: "Tink")?.play()
        let id = req.id
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) { [weak self] in self?.finish(id, .timedOut) }
    }

    private func finish(_ id: UUID, _ d: AgentApprovalDecision) {
        guard current == id, let i = queue.firstIndex(where: { $0.0.id == id }) else { return }
        let (_, cont) = queue.remove(at: i)
        current = nil
        panel?.orderOut(nil)
        panel = nil
        cont.resume(returning: d)
        // A pause between panels, so a click meant for one never lands on the next.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.showNext() }
    }
}

struct AgentApprovalView: View {
    private var lineCount: Int { req.command.split(separator: "\n", omittingEmptySubsequences: false).count }
    private static func isHidden(_ sc: Unicode.Scalar) -> Bool {
        (sc.value < 0x20 && sc != "\n" && sc != "\t") || (0x7F...0x9F).contains(sc.value) || (0x200B...0x200F).contains(sc.value)
            || (0x202A...0x202E).contains(sc.value) || (0x2066...0x2069).contains(sc.value) || sc.value == 0xFEFF
    }
    private var hiddenChars: Bool { req.command.unicodeScalars.contains(where: Self.isHidden) }
    /// The command with invisible characters made visible, cut to 8 lines unless expanded.
    private var visibleCommand: String {
        var out = ""
        for sc in req.command.unicodeScalars {
            if Self.isHidden(sc) { out += "\\u{\(String(sc.value, radix: 16, uppercase: true))}" } else { out.unicodeScalars.append(sc) }
        }
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false)
        if showAll || lines.count <= 8 { return out }
        return lines.prefix(8).joined(separator: "\n") + "\n… \(lines.count - 8) more lines — click Show all"
    }

    let req: AgentApprovalRequest
    let timeout: TimeInterval
    let done: (AgentApprovalDecision) -> Void
    @State private var acknowledged = false
    /// Buttons wake up after a moment so a stray click or keypress can't approve.
    @State private var armed = false
    @State private var showAll = false
    @State private var remaining: Int = 180
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var verb: String {
        switch req.kind {
        case .command: "run a command"
        case .read: "read a file"
        case .keystrokes: "type into your terminal"
        case .openTab: "open a terminal tab"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: req.destructive ? "exclamationmark.triangle.fill" : "cpu")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(req.destructive ? .red : Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background((req.destructive ? Color.red : Color.accentColor).opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(req.client.label) wants to \(verb)").font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    HStack(spacing: 4) {
                        Text(req.session.name.isEmpty ? req.session.subtitle : req.session.name).fontWeight(.medium)
                        Text("·").foregroundStyle(.tertiary)
                        Text(req.session.subtitle).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11.5))
                    if !req.session.folder.isEmpty {
                        Text(req.session.folder.map(FolderLabel.clean).joined(separator: " / "))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("Auto-denies in \(remaining / 60):\(String(format: "%02d", remaining % 60))")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            if lineCount > 1 || hiddenChars {
                HStack(spacing: 6) {
                    Text("\(lineCount) line\(lineCount == 1 ? "" : "s") · \(req.command.count) characters")
                    if hiddenChars { Text("· contains invisible characters (shown as \\u{…})").foregroundStyle(.orange) }
                    Spacer()
                    if lineCount > 8 { Button(showAll ? "Show less" : "Show all") { showAll.toggle() }.buttonStyle(.link) }
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(visibleCommand).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(minHeight: 44, maxHeight: showAll ? 420 : 160)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(req.destructive ? Color.red.opacity(0.6) : Color.primary.opacity(0.1)))
            if !req.findings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(req.findings, id: \.self) { f in
                        Label(f, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11.5))
                            .foregroundStyle(f.hasPrefix("runs with sudo") ? .orange : .red)
                    }
                }
            }
            if req.destructive {
                Toggle("I understand this can cause data loss or an outage", isOn: $acknowledged).font(.system(size: 12))
            }
            HStack {
                Button("Deny") { done(.deny) }.keyboardShortcut(.cancelAction)
                Spacer()
                if !req.destructive && req.kind != .openTab {
                    Button("Allow for 30 min") { done(.allowForSession) }
                        .disabled(!armed)
                        .help("Allow this \(req.client.label) conversation to \(verb) on this server without asking for 30 minutes. Destructive commands, sudo and credentials still ask.")
                }
                Button(req.destructive ? "Run anyway" : "Allow") { done(.allowOnce) }
                    .buttonStyle(.borderedProminent)
                    .tint(req.destructive ? .red : .accentColor)
                    .disabled(!armed || (req.destructive && !acknowledged))
            }
            .controlSize(.regular)
            Text("Runs over RohaXterm's own connection. Logged in the Activity Center. Change when to ask in Settings → AI Agents.")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
        }
        .padding(18)
        .frame(width: 520)
        .onAppear {
            remaining = Int(timeout)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { armed = true }
        }
        .onReceive(tick) { _ in remaining = max(0, remaining - 1) }
    }
}
