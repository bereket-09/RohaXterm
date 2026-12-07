import AppKit
import SwiftUI

// MARK: - Remote exec (rides the tab's ControlMaster, never logs in)

enum RemoteExec {
    /// Runs a POSIX sh script on the server over the existing master connection.
    /// Returns nil if the master isn't up or the command timed out.
    static func run(_ session: Session, script: String, timeout: TimeInterval = 20) async -> (status: Int32, out: String)? {
        await withCheckedContinuation { (cont: CheckedContinuation<(Int32, String)?, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: SSHCommand.ssh)
            p.arguments = SSHCommand.muxExecArgs(session)
            p.environment = SSHCommand.muxEnvironment()
            let out = Pipe(), inp = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = inp
            let data = LockedData()
            let group = DispatchGroup()
            group.enter()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { data.append(d) }
            }
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    cont.resume(returning: proc.terminationReason == .uncaughtSignal ? nil
                                : (proc.terminationStatus, String(decoding: data.value, as: UTF8.self)))
                }
            }
            do {
                try p.run()
                inp.fileHandleForWriting.writeQuietly(Data((script + "\n").utf8))
                try? inp.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: nil)
            }
        }
    }
}

// MARK: - Model

struct DockerContainer: Identifiable, Hashable {
    var id: String
    var name: String
    var image: String
    var state: String          // running, exited, restarting, paused, created, dead
    var status: String         // "Up 3 days (healthy)"
    var runningFor: String
    var ports: String
    var command: String
    var createdAt: String
    var networks: String
    var mounts: String
    var project: String?       // com.docker.compose.project
    var service: String?       // com.docker.compose.service
    var cpu: String?
    var mem: String?
    var memPerc: String?
    var netIO: String?

    var health: String? {
        // "unhealthy" contains "healthy", so the more specific states are checked first.
        for h in ["unhealthy", "health: starting", "healthy"] where status.contains("(\(h))") { return h }
        return nil
    }
    var isRunning: Bool { state == "running" }
    var isProblem: Bool { state == "restarting" || state == "dead" || health == "unhealthy" || (state == "exited" && !status.contains("(0)")) }
    var shortID: String { String(id.prefix(12)) }
}

@MainActor
final class DockerModel: ObservableObject {
    enum Availability: Equatable { case unknown, checking, available, notInstalled, noPermission(String), unreachable }

    @Published var availability: Availability = .unknown
    @Published var containers: [DockerContainer] = []
    @Published var usesSudo = false
    @Published var lastUpdate: Date?
    @Published var filter = ""
    @Published var showStopped = true

    /// Faster refresh (and live CPU/memory) while the panel is on screen.
    var panelVisible = false { didSet { if panelVisible != oldValue && panelVisible { stop(); start() } } }
    /// Set by the tab: only poll while its SSH connection is up (never opens a new login).
    var shouldPoll: () -> Bool = { true }

    let session: Session
    private var task: Task<Void, Never>?
    private var loadedOnce = false

    init(session: Session) { self.session = session }

    /// Docker CLI prefix to use in commands we type or copy.
    var docker: String { usesSudo ? "sudo docker" : "docker" }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let secs = await self?.tick() else { return }
                try? await Task.sleep(nanoseconds: secs * 1_000_000_000)
            }
        }
    }

    /// One poll; returns seconds until the next. Keeps watching in the background so the
    /// sidebar and tabs reflect containers that stop, restart or turn unhealthy.
    private func tick() async -> UInt64 {
        if shouldPoll() { await refresh(withStats: panelVisible) }
        if panelVisible { return 8 }
        switch availability {
        case .notInstalled, .noPermission: return 600
        default: return 30
        }
    }

    func stop() { task?.cancel(); task = nil }

    /// One quick probe after login so the tab can show a Docker badge.
    func detectOnce() {
        guard availability == .unknown else { return }
        Task { await refresh() }
    }

    nonisolated private static let script = scriptText(withStats: true)
    nonisolated private static let quickScript = scriptText(withStats: false)

    nonisolated private static func scriptText(withStats: Bool) -> String { #"""
    if ! command -v docker >/dev/null 2>&1; then echo "@@nodocker"; exit 0; fi
    D=docker
    if ! docker info >/dev/null 2>&1; then
      if sudo -n docker info >/dev/null 2>&1; then D="sudo -n docker"; echo "@@sudo";
      else echo "@@noperm"; docker info 2>&1 | grep -i -m1 -E "permission|denied|cannot connect" ; exit 0; fi
    fi
    echo "@@ps"; $D ps -a --format '{{json .}}' 2>/dev/null
    """# + (withStats ? #"""

    echo "@@stats"; $D stats --no-stream --format '{{json .}}' 2>/dev/null
    """# : "") + "\necho \"@@end\"" }

    func refresh(withStats: Bool = true) async {
        if availability == .unknown { availability = .checking }
        defer { LiveStatus.shared.refresh() }
        guard let (_, out) = await RemoteExec.run(session, script: withStats ? Self.script : Self.quickScript, timeout: 25) else {
            if containers.isEmpty { availability = .unreachable }
            return
        }
        if out.contains("@@nodocker") { availability = .notInstalled; containers = []; return }
        if out.contains("@@noperm") {
            let msg = out.components(separatedBy: "\n").dropFirst().first { !$0.isEmpty } ?? ""
            availability = .noPermission(msg.trimmingCharacters(in: .whitespaces)); containers = []; return
        }
        guard out.contains("@@end") else { if containers.isEmpty { availability = .unreachable }; return }
        usesSudo = out.contains("@@sudo")
        var fresh = Self.parse(out)
        if !withStats {  // keep the last CPU/memory figures between background polls
            let old = Dictionary(containers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for i in fresh.indices where fresh[i].isRunning {
                if let o = old[fresh[i].id] { fresh[i].cpu = o.cpu; fresh[i].mem = o.mem; fresh[i].memPerc = o.memPerc; fresh[i].netIO = o.netIO }
            }
        }
        if loadedOnce { logChanges(from: containers, to: fresh) }
        containers = fresh
        availability = .available
        lastUpdate = Date()
        loadedOnce = true
    }

    nonisolated static func parse(_ out: String) -> [DockerContainer] {
        var section = ""
        var list: [DockerContainer] = []
        var stats: [String: [String: String]] = [:]
        for line in out.split(separator: "\n", omittingEmptySubsequences: true) {
            let l = String(line)
            if l.hasPrefix("@@") { section = l; continue }
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any] else { continue }
            let str = { (k: String) in (obj[k] as? String) ?? "" }
            if section == "@@ps" {
                let labels = Self.parseLabels(str("Labels"))
                list.append(DockerContainer(
                    id: str("ID"), name: str("Names"), image: str("Image"), state: str("State").lowercased(),
                    status: str("Status"), runningFor: str("RunningFor"), ports: str("Ports"), command: str("Command"),
                    createdAt: str("CreatedAt"), networks: str("Networks"), mounts: str("Mounts"),
                    project: labels["com.docker.compose.project"], service: labels["com.docker.compose.service"]))
            } else if section == "@@stats" {
                let key = str("Name").isEmpty ? str("Container") : str("Name")
                stats[key] = ["cpu": str("CPUPerc"), "mem": str("MemUsage"), "memp": str("MemPerc"), "net": str("NetIO")]
            }
        }
        for i in list.indices {
            if let s = stats[list[i].name] ?? stats[list[i].shortID] {
                list[i].cpu = s["cpu"]; list[i].mem = s["mem"]; list[i].memPerc = s["memp"]; list[i].netIO = s["net"]
            }
        }
        return list
    }

    static let scriptForTest = script

    /// Activity entries when a container stops, starts, restarts or changes health.
    private func logChanges(from old: [DockerContainer], to new: [DockerContainer]) {
        let before = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for c in new {
            guard let o = before[c.name] else { continue }
            if o.state != c.state || o.health != c.health {
                let what = c.health.map { "\(c.state), \($0)" } ?? c.state
                Activity.log(.terminal, "docker-state", "Container \(c.name) is now \(what)", session: session,
                             detail: c.status, status: c.isProblem ? .failed : .info)
            }
        }
        let now = Set(new.map(\.name))
        for o in old where !now.contains(o.name) {
            Activity.log(.terminal, "docker-state", "Container \(o.name) was removed", session: session, status: .info)
        }
    }

    nonisolated private static func parseLabels(_ s: String) -> [String: String] {
        var d: [String: String] = [:]
        for part in s.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { d[String(kv[0])] = String(kv[1]) }
        }
        return d
    }

    var runningCount: Int { containers.filter(\.isRunning).count }

    /// Containers grouped by compose project ("" = standalone), filtered.
    var groups: [(project: String, items: [DockerContainer])] {
        let q = filter.lowercased()
        let visible = containers.filter { c in
            (showStopped || c.isRunning)
                && (q.isEmpty || c.name.lowercased().contains(q) || c.image.lowercased().contains(q) || (c.project ?? "").lowercased().contains(q))
        }
        let grouped = Dictionary(grouping: visible) { $0.project ?? "" }
        return grouped.keys.sorted { a, b in
            if a.isEmpty != b.isEmpty { return !a.isEmpty }
            return a.localizedStandardCompare(b) == .orderedAscending
        }.map { k in (k, grouped[k]!.sorted { ($0.service ?? $0.name).localizedStandardCompare($1.service ?? $1.name) == .orderedAscending }) }
    }

    // MARK: Commands (read-only: logs, inspect, copy. Never start/stop.)

    func logsCommand(_ c: DockerContainer, follow: Bool = true, tail: Int = 200) -> String {
        "\(docker) logs \(follow ? "-f " : "")--tail \(tail) --timestamps \(SSHCommand.shellQuote(c.name))"
    }

    func composeLogsCommand(_ project: String, tail: Int = 100) -> String {
        "\(docker) compose -p \(SSHCommand.shellQuote(project)) logs -f --tail \(tail)"
    }

    func execCommand(_ c: DockerContainer) -> String {
        "\(docker) exec -it \(SSHCommand.shellQuote(c.name)) sh -c 'command -v bash >/dev/null && exec bash || exec sh'"
    }

    func inspectCommand(_ c: DockerContainer) -> String { "\(docker) inspect \(SSHCommand.shellQuote(c.name))" }

    func saveLogsCommand(_ c: DockerContainer) -> String {
        "\(docker) logs --timestamps \(SSHCommand.shellQuote(c.name)) > \(SSHCommand.shellQuote(c.name + "-"))$(date +%Y%m%d-%H%M%S).log 2>&1"
    }
}

// MARK: - Panel

struct DockerPanel: View {
    @ObservedObject var model: DockerModel
    @ObservedObject var tab: TabItem
    @ObservedObject var window: WindowModel
    @State private var detail: DockerContainer?
    /// Stacks the user opened or closed by hand; the rest follow `openByDefault`.
    @State private var openOverride: [String: Bool] =
        UserDefaults.standard.dictionary(forKey: "docker.groupOpen") as? [String: Bool] ?? [:]
    @State private var toast: String?

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Docker", subtitle: subtitle) {
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(HoverButtonStyle()).help("Refresh").accessibilityLabel("Refresh")
                Menu {
                    Toggle("Show Stopped Containers", isOn: $model.showStopped)
                    Divider()
                    Button("Copy “docker ps” Command") { copy("\(model.docker) ps -a") }
                    Button("Copy “docker stats” Command") { copy("\(model.docker) stats") }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            content
            if let toast {
                Text(toast).font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(6).frame(maxWidth: .infinity)
                    .background(DS.chrome)
                    .transition(.opacity)
            }
        }
        .onAppear { model.panelVisible = true; model.start() }
        .onDisappear { model.panelVisible = false }
        .sheet(item: $detail) { c in ContainerDetail(c: c, model: model).frame(width: 520) }
    }

    private var subtitle: String {
        switch model.availability {
        case .available: "\(model.runningCount) running · \(model.containers.count) total"
        case .checking, .unknown: "checking…"
        default: tab.session.subtitle
        }
    }

    @ViewBuilder private var content: some View {
        switch model.availability {
        case .unknown, .checking:
            VStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for Docker…").font(.system(size: 11)).foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .notInstalled:
            EmptyPanel(icon: DockerWhale.symbolName, text: "Docker isn't installed on this server.")
        case .noPermission(let msg):
            VStack(spacing: 10) {
                Image(systemName: "lock").font(.system(size: 24, weight: .light))
                Text("Docker is installed, but this user can't reach it.").font(.callout).multilineTextAlignment(.center)
                if !msg.isEmpty { Text(msg).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                Text("Add the user to the docker group, or allow passwordless sudo for docker.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .foregroundStyle(.secondary).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unreachable:
            EmptyPanel(icon: "bolt.horizontal.circle", text: "Waiting for the SSH connection…")
        case .available:
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("Filter containers", text: $model.filter).textFieldStyle(.plain).font(.system(size: 12))
                }
                .padding(.horizontal, 8).frame(height: 26)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 10).padding(.bottom, 6)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(model.groups, id: \.project) { g in
                            Section {
                                if isOpen(g.project, g.items) {
                                    ForEach(g.items) { c in
                                        ContainerRow(c: c, inCompose: !g.project.isEmpty)
                                            .contentShape(Rectangle())
                                            .onTapGesture(count: 2) { viewLogs(c) }
                                            .contextMenu { menu(c) }
                                    }
                                }
                            } header: { groupHeader(g.project, g.items) }
                        }
                    }
                }
                if model.containers.isEmpty {
                    EmptyPanel(icon: "shippingbox", text: "No containers on this server.")
                }
            }
        }
    }

    private func groupHeader(_ project: String, _ items: [DockerContainer]) -> some View {
        let up = items.filter(\.isRunning).count
        let bad = items.contains(where: \.isProblem)
        return HStack(spacing: 6) {
            Image(systemName: isOpen(project, items) ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary).frame(width: 10)
            Image(systemName: project.isEmpty ? "shippingbox" : "square.stack.3d.up.fill")
                .font(.system(size: 11)).foregroundStyle(project.isEmpty ? Color.secondary : Color.cyan)
            Text(project.isEmpty ? "Standalone" : project).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
            if let p = product(items) { OwnerTag(owner: p.name) }
            if bad { Circle().fill(.red).frame(width: 6, height: 6) }
            Spacer()
            Text("\(up)/\(items.count)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary)
            if !project.isEmpty {
                Menu {
                    Button("Show Compose Logs in Terminal") { send(model.composeLogsCommand(project)) }
                    Button("Copy Compose Logs Command") { copy(model.composeLogsCommand(project)) }
                    Button("Copy “compose ps” Command") { copy("\(model.docker) compose -p \(SSHCommand.shellQuote(project)) ps") }
                } label: { Image(systemName: "ellipsis.circle").font(.system(size: 11)) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(DS.panel)
        .contentShape(Rectangle())
        .onTapGesture {
            let open = !isOpen(project, items)
            openOverride[project] = open == openByDefault(project, items) ? nil : open
            UserDefaults.standard.set(openOverride.count > 200 ? [:] : openOverride, forKey: "docker.groupOpen")
        }
    }

    // MARK: Folding

    private func product(_ items: [DockerContainer]) -> ProductCatalog.Product? {
        items.lazy.compactMap { ProductCatalog.current.product(image: $0.image, name: $0.name) }.first
    }

    /// On servers running a known product (products.json), only the product's stacks start open; supporting
    /// stacks (Kafka, PostgreSQL, Redis, Scylla…) start folded unless something is wrong.
    private func openByDefault(_ project: String, _ items: [DockerContainer]) -> Bool {
        if items.contains(where: \.isProblem) || !model.filter.isEmpty { return true }
        let serverHasProduct = model.containers.contains { ProductCatalog.current.product(image: $0.image, name: $0.name) != nil }
        return !serverHasProduct || product(items) != nil
    }

    private func isOpen(_ project: String, _ items: [DockerContainer]) -> Bool {
        openOverride[project] ?? openByDefault(project, items)
    }

    @ViewBuilder private func menu(_ c: DockerContainer) -> some View {
        Button("View Logs in Terminal") { viewLogs(c) }
        Button("View Logs in New Tab") { logsInNewTab(c) }
        Divider()
        Button("Copy Logs Command") { copy(model.logsCommand(c)) }
        Button("Copy “Save Logs to File” Command") { copy(model.saveLogsCommand(c)) }
        Button("Copy Shell (exec) Command") { copy(model.execCommand(c)) }
        Button("Copy Inspect Command") { copy(model.inspectCommand(c)) }
        Divider()
        Button("Copy Container Name") { copy(c.name) }
        Button("Copy Container ID") { copy(c.id) }
        Button("Copy Image") { copy(c.image) }
        Divider()
        Button("Details…") { detail = c }
    }

    private func viewLogs(_ c: DockerContainer) {
        send(model.logsCommand(c))
        Activity.log(.terminal, "docker-logs", "Opened logs for container \(c.name)", session: tab.session,
                     detail: model.logsCommand(c), status: .info)
    }

    /// Types a command into this tab's terminal (no auto-execution elsewhere).
    private func send(_ cmd: String) {
        window.select(tab.id)
        switch tab.typeCommandAtPrompt(cmd) {
        case .sent: flash("Sent to terminal: \(cmd)")
        case .notConnected: flash("Not sent: this tab is not logged in yet.")
        case .busy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            flash("Not sent: the terminal is busy or has text typed. The command was copied instead.")
        }
    }

    private func logsInNewTab(_ c: DockerContainer) {
        var s = tab.session
        s.id = UUID()
        s.name = "\(c.name) logs"
        s.startupCommand = model.logsCommand(c)
        s.icon = "shippingbox"
        Activity.log(.terminal, "docker-logs", "Opened logs for container \(c.name) in a new tab", session: tab.session,
                     detail: model.logsCommand(c), status: .info)
        window.open(s)
        window.active?.offerSave = false
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        flash("Copied: \(s)")
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { if toast == s { toast = nil } } }
    }
}

struct ContainerRow: View {
    let c: DockerContainer
    let inCompose: Bool
    @State private var hover = false

    var stateColor: Color {
        if c.isProblem { return .red }
        if c.health == "health: starting" { return .yellow }
        switch c.state {
        case "running": return .green
        case "paused": return .yellow
        default: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(stateColor).frame(width: 7, height: 7).padding(.top, 5)
                .shadow(color: c.isRunning ? stateColor.opacity(0.6) : .clear, radius: 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(inCompose ? (c.service ?? c.name) : c.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if let h = c.health {
                        Text(h == "health: starting" ? "starting" : h)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .foregroundStyle(h == "healthy" ? Color.green : h == "unhealthy" ? .red : .yellow)
                            .background((h == "healthy" ? Color.green : h == "unhealthy" ? .red : .yellow).opacity(0.12), in: Capsule())
                    }
                }
                Text(c.image).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 8) {
                    Label(c.status.replacingOccurrences(of: " (healthy)", with: "").replacingOccurrences(of: " (unhealthy)", with: ""),
                          systemImage: c.isRunning ? "clock" : "stop.circle")
                    if let cpu = c.cpu, c.isRunning { Label(cpu, systemImage: "cpu") }
                    if let mem = c.mem, c.isRunning { Label(mem.components(separatedBy: " / ").first ?? mem, systemImage: "memorychip") }
                }
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
                .labelStyle(TightLabel())
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 5)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .help("\(c.name)\n\(c.image)\n\(c.status)\(c.ports.isEmpty ? "" : "\nPorts: \(c.ports)")\nDouble-click: logs in terminal")
    }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon.font(.system(size: 9)); configuration.title }
    }
}

struct ContainerDetail: View {
    let c: DockerContainer
    let model: DockerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SessionBadge(symbol: "shippingbox.fill", color: c.isProblem ? "red" : c.isRunning ? "green" : "gray", size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.name).font(.system(size: 15, weight: .semibold))
                    Text(c.image).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Status", c.status)
                row("State", c.state)
                if let p = c.project { row("Compose", "\(p) / \(c.service ?? "-")") }
                row("ID", c.shortID)
                row("Created", c.createdAt)
                if !c.ports.isEmpty { row("Ports", c.ports) }
                if !c.networks.isEmpty { row("Networks", c.networks) }
                if !c.mounts.isEmpty { row("Mounts", c.mounts) }
                row("Command", c.command)
                if let cpu = c.cpu { row("CPU", cpu) }
                if let m = c.mem { row("Memory", "\(m)  (\(c.memPerc ?? ""))") }
                if let n = c.netIO { row("Net I/O", n) }
            }
            .font(.system(size: 11.5))
            HStack {
                Button("Copy Logs Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.logsCommand(c), forType: .string)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).lineLimit(3)
        }
    }
}

/// Small whale-count badge on tabs whose server runs Docker.
struct DockerTabBadge: View {
    @ObservedObject var model: DockerModel
    var body: some View {
        if model.availability == .available {
            HStack(spacing: 2) {
                Image(systemName: "shippingbox.fill").font(.system(size: 8.5))
                Text("\(model.runningCount)").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(model.containers.contains(where: \.isProblem) ? Color.red : Color.cyan)
            .help("Docker: \(model.runningCount) running of \(model.containers.count)")
            .accessibilityLabel("Docker: \(model.runningCount) running of \(model.containers.count)")
        }
    }
}

// MARK: - Self-test (`TermDeck --docker-selftest`)

enum DockerSelfTest {
    @MainActor static func run() -> Int32 {
        var ok = true
        func check(_ name: String, _ c: Bool) { print((c ? "PASS " : "FAIL ") + name); ok = ok && c }
        let sample = """
        @@ps
        {"Command":"\\"java -jar app.jar\\"","CreatedAt":"2026-11-20 10:11:12 +0000 UTC","ID":"3f2a1b4c5d6e7f8091a2b3c4d5e6f708","Image":"registry/shop-api:1.4.2","Labels":"com.docker.compose.project=shop,com.docker.compose.service=api,maintainer=x","LocalVolumes":"0","Mounts":"/data","Names":"shop-api-1","Networks":"shop_default","Ports":"0.0.0.0:8080->8080/tcp","RunningFor":"6 days ago","Size":"0B","State":"running","Status":"Up 6 days (healthy)"}
        {"Command":"\\"docker-entrypoint.s…\\"","CreatedAt":"2026-11-20 10:11:10 +0000 UTC","ID":"aa11bb22cc33","Image":"postgres:16","Labels":"com.docker.compose.project=shop,com.docker.compose.service=db","LocalVolumes":"1","Mounts":"pgdata","Names":"shop-db-1","Networks":"shop_default","Ports":"5432/tcp","RunningFor":"6 days ago","Size":"0B","State":"restarting","Status":"Restarting (1) 12 seconds ago"}
        {"Command":"\\"nginx\\"","CreatedAt":"2026-10-01 09:00:00 +0000 UTC","ID":"ff00ee11dd22","Image":"nginx:1.27","Labels":"","LocalVolumes":"0","Mounts":"","Names":"edge-nginx","Networks":"bridge","Ports":"","RunningFor":"8 weeks ago","Size":"0B","State":"exited","Status":"Exited (137) 2 days ago"}
        @@stats
        {"BlockIO":"1MB / 0B","CPUPerc":"3.41%","Container":"3f2a1b4c5d6e","ID":"3f2a1b4c5d6e","MemPerc":"12.50%","MemUsage":"512MiB / 4GiB","Name":"shop-api-1","NetIO":"1.2GB / 900MB","PIDs":"52"}
        @@end
        """
        let list = DockerModel.parse(sample)
        check("3 containers parsed", list.count == 3)
        let api = list.first { $0.name == "shop-api-1" }
        check("compose project/service from labels", api?.project == "shop" && api?.service == "api")
        check("health parsed", api?.health == "healthy")
        func probe(_ st: String) -> String? {
            DockerContainer(id: "x", name: "x", image: "x", state: "running", status: st, runningFor: "", ports: "", command: "", createdAt: "", networks: "", mounts: "").health
        }
        check("unhealthy is not shown as healthy", probe("Up 2 minutes (unhealthy)") == "unhealthy")
        check("starting health parsed", probe("Up 5 seconds (health: starting)") == "health: starting")
        check("no health check", probe("Up 3 days") == nil)
        check("stats joined (CPU, memory)", api?.cpu == "3.41%" && api?.mem == "512MiB / 4GiB")
        check("restarting flagged as problem", list.first { $0.name == "shop-db-1" }?.isProblem == true)
        check("exit 137 flagged as problem", list.first { $0.name == "edge-nginx" }?.isProblem == true)
        let m = DockerModel(session: Session(name: "t", kind: .ssh, host: "h", port: 22, username: "u"))
        m.containers = list
        m.availability = .available
        check("grouped: shop first, standalone last", m.groups.map(\.project) == ["shop", ""])
        if let api {
            check("logs command is read-only and quoted", m.logsCommand(api) == "docker logs -f --tail 200 --timestamps shop-api-1")
        }
        m.usesSudo = true
        check("sudo prefix when needed", m.composeLogsCommand("shop").hasPrefix("sudo docker compose -p shop logs"))

        // Run the real detection script against the local docker (if any), as the server would.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-s"]
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
        p.environment = env
        try? p.run()
        inp.fileHandleForWriting.writeQuietly(Data(DockerModel.scriptForTest.utf8)); try? inp.fileHandleForWriting.close()
        // Read before waiting: a full pipe would otherwise block the script forever.
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        check("real script runs and ends cleanly (\(text.contains("@@nodocker") ? "no docker" : text.contains("@@noperm") ? "no permission" : "docker reachable"))",
              text.contains("@@end") || text.contains("@@nodocker") || text.contains("@@noperm"))

        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }
}
