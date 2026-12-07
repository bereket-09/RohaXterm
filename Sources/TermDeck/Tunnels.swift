import AppKit
import SwiftUI

// MARK: - Manager

enum TunnelState: Equatable {
    case starting
    case running
    case failed(String)
    case stopped
}

@MainActor
final class TunnelManager: ObservableObject {
    static let shared = TunnelManager()

    @Published var running: [UUID: TunnelState] = [:]

    private var processes: [UUID: Process] = [:]
    /// Askpass broker tokens, revoked when the tunnel stops.
    private var tokens: [UUID: String] = [:]
    private var stderrBuffers: [UUID: LockedData] = [:]
    private var intentionalStops: Set<UUID> = []
    private var generation: [UUID: Int] = [:]
    private var startedAt: [UUID: Date] = [:]

    private func tunnel(_ id: UUID) -> Tunnel? { SessionStore.shared.library.tunnels.first { $0.id == id } }
    private func via(_ t: Tunnel?) -> Session? { t?.viaSession.flatMap { SessionStore.shared.session($0) } }

    func isRunning(_ id: UUID) -> Bool {
        switch running[id] {
        case .starting, .running: true
        default: false
        }
    }

    func start(_ t: Tunnel) {
        guard !isRunning(t.id) else { return }
        guard let vid = t.viaSession, let session = SessionStore.shared.session(vid), session.kind == .ssh || session.kind == .ssm else {
            running[t.id] = .failed("Choose an SSH or AWS SSM session to tunnel through.")
            return
        }
        var exe = SSHCommand.ssh
        var args: [String]
        var env: [String: String]
        if session.kind == .ssm {
            guard let aws = SSMCommand.aws else { running[t.id] = .failed("The AWS CLI isn't installed."); return }
            guard let a = SSMCommand.tunnelArgs(session, t) else {
                running[t.id] = .failed("AWS SSM supports local port forwards only."); return
            }
            exe = aws; args = a; env = SSMCommand.environment()
        } else {
            args = SSHCommand.tunnelArgs(session, t)
            env = SSHCommand.environment(for: session)
        }
        let gen = (generation[t.id] ?? 0) + 1
        generation[t.id] = gen
        intentionalStops.remove(t.id)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let buf = LockedData()
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { buf.append(d) }
        }
        let id = t.id
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.didExit(id, gen: gen, status: status) }
            }
        }
        do {
            try p.run()
        } catch {
            env["TERMDECK_ASKPASS_TOKEN"].map(AskPassBroker.shared.revoke)
            running[id] = .failed(error.localizedDescription)
            return
        }
        processes[id] = p
        tokens[id] = env["TERMDECK_ASKPASS_TOKEN"]
        stderrBuffers[id] = buf
        running[id] = .starting

        // ExitOnForwardFailure / auth errors end the process quickly; survive this long = up.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, self.generation[id] == gen, case .starting = self.running[id] ?? .stopped else { return }
            if self.processes[id]?.isRunning == true {
                self.running[id] = .running
                self.startedAt[id] = Date()
                let t = self.tunnel(id)
                Activity.log(.tunnel, "start", "Tunnel “\(t?.name.ifEmpty(t?.summary ?? "") ?? "")” started",
                             session: self.via(t), detail: t?.summary ?? "")
            }
        }
    }

    func stop(_ id: UUID) {
        if case .running = running[id] ?? .stopped {
            let t = tunnel(id)
            Activity.log(.tunnel, "stop", "Tunnel “\(t?.name.ifEmpty(t?.summary ?? "") ?? "")” stopped", session: via(t),
                         detail: t?.summary ?? "", duration: startedAt[id].map { Date().timeIntervalSince($0) })
        }
        startedAt[id] = nil
        intentionalStops.insert(id)
        if let p = processes[id], p.isRunning { p.terminate() } else { cleanup(id) }
        running[id] = .stopped
    }

    func stopAll() {
        for id in Array(processes.keys) { stop(id) }
    }

    func startAutoStart() {
        for t in SessionStore.shared.library.tunnels where t.autoStart { start(t) }
    }

    private func didExit(_ id: UUID, gen: Int, status: Int32) {
        guard generation[id] == gen else { return }
        let wasIntentional = intentionalStops.contains(id)
        let text = String(decoding: stderrBuffers[id]?.value ?? Data(), as: UTF8.self)
        cleanup(id)
        if wasIntentional {
            intentionalStops.remove(id)
            running[id] = .stopped
            return
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
        let msg = lines.suffix(2).joined(separator: " ")
        let reason = msg.isEmpty ? "ssh exited with status \(status)" : msg
        running[id] = .failed(reason)
        let t = tunnel(id)
        Activity.log(.tunnel, "fail", "Tunnel “\(t?.name.ifEmpty(t?.summary ?? "") ?? "")” failed", session: via(t),
                     detail: [t?.summary ?? "", reason].joined(separator: "\n"), status: .failed,
                     duration: startedAt[id].map { Date().timeIntervalSince($0) })
        startedAt[id] = nil
    }

    private func cleanup(_ id: UUID) {
        processes[id] = nil
        stderrBuffers[id] = nil
        if let tok = tokens.removeValue(forKey: id) { AskPassBroker.shared.revoke(tok) }
    }
}

// MARK: - Panel

struct TunnelsPanel: View {
    @ObservedObject private var store = SessionStore.shared
    @ObservedObject private var manager = TunnelManager.shared
    @State private var editing: Tunnel?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Tunnels").font(.system(size: 12, weight: .semibold))
                Text("\(store.library.tunnels.count)")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                Spacer()
                Button { editing = Tunnel() } label: {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle())
                .help("New tunnel")
                .accessibilityLabel("New tunnel")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(height: DS.tabHeight)
            Rectangle().fill(DS.hairline).frame(height: 1)

            if store.library.tunnels.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.library.tunnels) { t in
                            TunnelRow(tunnel: t, onEdit: { editing = t })
                            Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, 12)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(maxHeight: .infinity)
        .background(DS.panel)
        .sheet(item: $editing) { t in TunnelEditor(tunnel: t) }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "arrow.left.arrow.right").font(.system(size: 22)).foregroundStyle(.tertiary)
            Text("No tunnels").font(.system(size: 12, weight: .medium))
            Text("SSH tunnels forward a local or remote port through a server, or run a SOCKS proxy. Add one to reach databases and internal web apps securely.")
                .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("New Tunnel") { editing = Tunnel() }.controlSize(.small)
            Spacer()
        }
        .padding(.horizontal, 20)
    }
}

private struct TunnelRow: View {
    let tunnel: Tunnel
    var onEdit: () -> Void
    @ObservedObject private var manager = TunnelManager.shared
    @ObservedObject private var store = SessionStore.shared
    @State private var hover = false

    private var state: TunnelState { manager.running[tunnel.id] ?? .stopped }
    private var active: Bool { manager.isRunning(tunnel.id) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(dotColor).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(tunnel.name.ifEmpty(tunnel.summary)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(tunnel.summary).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                Text(via).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
                if case .failed(let m) = state {
                    Text(m).font(.system(size: 10)).foregroundStyle(.red).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Button {
                if active { manager.stop(tunnel.id) } else { manager.start(tunnel) }
            } label: {
                Image(systemName: active ? "stop.fill" : "play.fill").font(.system(size: 10))
                    .foregroundStyle(active ? Color.red : Color.green)
            }
            .buttonStyle(HoverButtonStyle())
            .help(active ? "Stop tunnel" : "Start tunnel")
            .accessibilityLabel(active ? "Stop tunnel" : "Start tunnel")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onEdit() }
        .contextMenu {
            Button("Edit…") { onEdit() }
            Button("Duplicate") {
                var c = tunnel
                c.id = UUID(); c.name = tunnel.name + " copy"
                store.upsertTunnel(c)
            }
            Divider()
            Button("Delete", role: .destructive) {
                manager.stop(tunnel.id)
                store.deleteTunnel(tunnel.id)
            }
        }
    }

    private var via: String {
        if let id = tunnel.viaSession, let s = store.session(id) { return "via " + s.name.ifEmpty(s.host) }
        return "no session selected"
    }

    private var dotColor: Color {
        switch state {
        case .running: .green
        case .starting: .yellow
        case .failed: .red
        case .stopped: .gray.opacity(0.6)
        }
    }
}

// MARK: - Editor

struct TunnelEditor: View {
    @State var tunnel: Tunnel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = SessionStore.shared

    private var sessions: [Session] {
        store.library.sessions.filter { $0.kind == .ssh || $0.kind == .ssm }.sorted {
            let a = $0.folder.joined(separator: "/"), b = $1.folder.joined(separator: "/")
            return a == b ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }

    private func label(_ s: Session) -> String {
        (s.folder.isEmpty ? "" : s.folder.joined(separator: " › ") + " › ") + s.name.ifEmpty(s.host)
    }

    private var valid: Bool {
        tunnel.viaSession != nil && (1...65535).contains(tunnel.listenPort)
            && (tunnel.kind == .dynamic || (!tunnel.destHost.isEmpty && (1...65535).contains(tunnel.destPort)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(store.library.tunnels.contains { $0.id == tunnel.id } ? "Edit Tunnel" : "New Tunnel")
                .font(.system(size: 14, weight: .semibold))
            Form {
                TextField("Name", text: $tunnel.name)
                Picker("Type", selection: $tunnel.kind) {
                    ForEach(TunnelKind.allCases) { Text($0.label).tag($0) }
                }
                TextField(tunnel.kind == .remote ? "Remote port" : "Listen port", value: $tunnel.listenPort, format: .number.grouping(.never))
                if tunnel.kind != .dynamic {
                    TextField("Destination host", text: $tunnel.destHost)
                    TextField("Destination port", value: $tunnel.destPort, format: .number.grouping(.never))
                }
                Picker("Via session", selection: $tunnel.viaSession) {
                    Text("Select…").tag(UUID?.none)
                    ForEach(sessions) { Text(label($0)).tag(UUID?.some($0.id)) }
                }
                Toggle("Start automatically when RohaXterm launches", isOn: $tunnel.autoStart)
            }
            .formStyle(.grouped)
            HStack {
                Text(tunnel.summary).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    store.upsertTunnel(tunnel)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}
