import AppKit
import SwiftUI

/// Shared actions for cloud panels: type a read-only command into the tab, or copy.
@MainActor private struct PanelActions {
    let tab: TabItem
    let window: WindowModel
    let flash: (String) -> Void

    func send(_ cmd: String) {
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

    func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        flash("Copied: \(s.count > 80 ? String(s.prefix(80)) + "…" : s)")
    }
}

private struct Toast: View {
    let text: String?
    var body: some View {
        if let text {
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                .padding(6).frame(maxWidth: .infinity).background(DS.chrome).transition(.opacity)
        }
    }
}

private struct SectionHeader: View {
    let title: String
    var icon: String
    var count: String = ""
    var open: Bool
    var alert: Color? = nil
    var tint: Color = .secondary
    let toggle: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary).frame(width: 10)
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(tint)
            Text(title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
            if let alert { Circle().fill(alert).frame(width: 6, height: 6) }
            Spacer()
            Text(count).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(DS.panel)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(title), \(open ? "expanded" : "collapsed")")
    }
}

private struct FactRow: View {
    let k: String
    let v: String
    var body: some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v.isEmpty ? "–" : v).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                .truncationMode(.middle)
        }
    }
}

// MARK: - Kubernetes

struct KubePanel: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var tab: TabItem
    @ObservedObject var window: WindowModel
    @State private var filter = ""
    @State private var showCompleted = false
    @State private var openOverride: [String: Bool] =
        UserDefaults.standard.dictionary(forKey: "kube.groupOpen") as? [String: Bool] ?? [:]
    @State private var detail: KubePod?
    @State private var toast: String?

    private var actions: PanelActions { PanelActions(tab: tab, window: window) { flash($0) } }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Kubernetes", subtitle: subtitle) {
                if model.loading { ProgressView().controlSize(.mini) }
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(HoverButtonStyle()).help("Refresh").accessibilityLabel("Refresh")
                Menu {
                    Toggle("Show Completed Job Pods", isOn: $showCompleted)
                    Divider()
                    Button("Expand All Namespaces") { setAll(true) }
                    Button("Collapse All Namespaces") { setAll(false) }
                    Button("Reset Folding") { openOverride = [:]; save() }
                    Divider()
                    Button("Show Pods in Terminal") { actions.send("kubectl get pods -A") }
                    Button("Show Warnings in Terminal") { actions.send("kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -30") }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            content
            Toast(text: toast)
        }
        .onAppear { model.appear(.kube) }
        .onDisappear { model.disappear(.kube) }
        .sheet(item: $detail) { p in PodDetail(pod: p, model: model, actions: actions).frame(width: 560) }
    }

    private var subtitle: String {
        switch model.kube {
        case .ok:
            let c = model.eksCluster ?? model.context
            return "\(c.isEmpty ? "" : c + " · ")\(model.runningPods) running"
        case .unknown: return "checking…"
        default: return tab.session.subtitle
        }
    }

    @ViewBuilder private var content: some View {
        if let e = model.error, model.lastUpdate == nil {
            EmptyPanel(icon: "exclamationmark.triangle", text: e)
        } else {
            switch model.kube {
            case .unknown:
                VStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for kubectl…").font(.system(size: 11)).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .none:
                EmptyPanel(icon: "circle.hexagongrid", text: "kubectl isn't installed on this server.")
            case .error(let e):
                VStack(spacing: 10) {
                    Image(systemName: "lock").font(.system(size: 24, weight: .light))
                    Text("kubectl is installed, but the cluster didn't answer.").font(.callout).multilineTextAlignment(.center)
                    Text(e).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ok:
                list
            }
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            summary
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField("Filter pods, namespaces, images", text: $filter).textFieldStyle(.plain).font(.system(size: 12))
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 10).padding(.bottom, 6)
            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 10.5)).foregroundStyle(.orange)
                    .padding(.horizontal, 10).padding(.bottom, 4).lineLimit(2)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if !model.cronJobs.isEmpty {
                        Section {
                            if isOpen("@cronjobs", default: model.failedCronJobs > 0 || !filter.isEmpty) {
                                ForEach(filteredCronJobs) { c in
                                    KubeCronJobRow(c: c)
                                        .contextMenu {
                                            Button("Show Recent Jobs in Terminal") { actions.send(model.cronJobHistoryCommand(c)) }
                                            Button("Copy Name") { actions.copy(c.name) }
                                            Button("Copy Schedule") { actions.copy(c.schedule) }
                                        }
                                }
                            }
                        } header: {
                            SectionHeader(title: "CronJobs", icon: "clock.arrow.circlepath", count: "\(model.cronJobs.count)",
                                          open: isOpen("@cronjobs", default: model.failedCronJobs > 0 || !filter.isEmpty),
                                          alert: model.failedCronJobs > 0 ? .orange : nil, tint: .purple) {
                                toggle("@cronjobs", default: model.failedCronJobs > 0 || !filter.isEmpty)
                            }
                        }
                    }
                    ForEach(model.podsByNamespace(showCompleted: showCompleted, filter: filter), id: \.ns) { g in
                        let def = defaultOpen(g.ns, g.pods)
                        Section {
                            if isOpen(g.ns, default: def) {
                                ForEach(g.pods) { p in
                                    PodRow(p: p)
                                        .onTapGesture(count: 2) { actions.send(model.logsCommand(p)) }
                                        .onTapGesture { detail = p }
                                        .contextMenu { menu(p) }
                                }
                            }
                        } header: {
                            let bad = g.pods.filter(\.isProblem).count
                            SectionHeader(title: g.ns, icon: CloudModel.isSystemNamespace(g.ns) ? "square.dashed" : "square.stack.3d.up.fill",
                                          count: "\(g.pods.filter(\.isRunning).count)/\(g.pods.count)", open: isOpen(g.ns, default: def),
                                          alert: bad > 0 ? .red : g.pods.contains(where: \.isWarning) ? .orange : nil,
                                          tint: CloudModel.isSystemNamespace(g.ns) ? .secondary : .cyan) {
                                toggle(g.ns, default: def)
                            }
                        }
                    }
                    if !model.events.isEmpty {
                        Section {
                            if isOpen("@events", default: false) {
                                ForEach(model.events.reversed()) { e in
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 5) {
                                            Pill(text: e.reason, color: .orange)
                                            Text(e.object).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                            Spacer()
                                            Text(shortAge(e.time)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary)
                                        }
                                        Text(e.message).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 4)
                                    .help("\(e.ns) · \(e.object)\n\(e.message)")
                                }
                            }
                        } header: {
                            SectionHeader(title: "Recent warnings", icon: "exclamationmark.triangle", count: "\(model.events.count)",
                                          open: isOpen("@events", default: false), tint: .orange) { toggle("@events", default: false) }
                        }
                    }
                }
            }
        }
    }

    private var summary: some View {
        let ready = model.nodes.filter(\.ready).count
        let versions = Set(model.nodes.map(\.version)).sorted().joined(separator: ", ")
        return HStack(spacing: 10) {
            Label("\(ready)/\(model.nodes.count) nodes", systemImage: "server.rack")
                .foregroundStyle(ready < model.nodes.count ? Color.red : .secondary)
            Label("\(model.runningPods) pods", systemImage: "circle.grid.2x2")
            if model.problemPods > 0 { Label("\(model.problemPods) failing", systemImage: "xmark.octagon").foregroundStyle(.red) }
            Spacer()
            if !versions.isEmpty { Text(versions).foregroundStyle(.tertiary) }
        }
        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary).labelStyle(TightLabel())
        .padding(.horizontal, 12).padding(.bottom, 6)
        .help(model.nodes.map { "\($0.name)  \($0.ready ? "Ready" : "NotReady")  \($0.type)  \($0.version)" }.joined(separator: "\n"))
    }

    private var filteredCronJobs: [KubeCronJob] {
        let q = filter.lowercased()
        return model.cronJobs.filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.ns.lowercased().contains(q) }
            .sorted { ($0.lastRunFailed ? 0 : 1, $0.ns, $0.name) < ($1.lastRunFailed ? 0 : 1, $1.ns, $1.name) }
    }

    @ViewBuilder private func menu(_ p: KubePod) -> some View {
        Button("View Logs in Terminal") { actions.send(model.logsCommand(p)) }
        if p.restarts > 0 { Button("View Previous Logs (before restart)") { actions.send(model.logsCommand(p, follow: false, previous: true)) } }
        Button("Describe in Terminal") { actions.send(model.describeCommand(p)) }
        Divider()
        Button("Copy Logs Command") { actions.copy(model.logsCommand(p)) }
        Button("Copy Shell (exec) Command") { actions.copy(model.execCommand(p)) }
        Button("Copy Pod Name") { actions.copy(p.name) }
        Divider()
        Button("Details…") { detail = p }
    }

    // Folding: application namespaces open, system namespaces folded unless something is wrong.
    private func defaultOpen(_ ns: String, _ pods: [KubePod]) -> Bool {
        if !filter.isEmpty || pods.contains(where: \.isProblem) { return true }
        return !CloudModel.isSystemNamespace(ns)
    }
    private func isOpen(_ k: String, default d: Bool) -> Bool { openOverride[k] ?? d }
    private func toggle(_ k: String, default d: Bool) {
        let open = !isOpen(k, default: d)
        openOverride[k] = open == d ? nil : open
        save()
    }
    private func setAll(_ open: Bool) {
        for g in model.podsByNamespace(showCompleted: showCompleted, filter: "") { openOverride[g.ns] = open }
        openOverride["@cronjobs"] = open
        save()
    }
    private func save() { UserDefaults.standard.set(openOverride.count > 300 ? [:] : openOverride, forKey: "kube.groupOpen") }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { if toast == s { toast = nil } } }
    }
}

struct PodRow: View {
    let p: KubePod
    @State private var hover = false

    private var color: Color { p.isProblem ? .red : p.isWarning ? .orange : p.isRunning ? .green : p.isCompleted ? .secondary : .yellow }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7).padding(.top, 5)
                .shadow(color: p.isRunning ? color.opacity(0.6) : .clear, radius: 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(p.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if p.status != "Running" { Pill(text: p.status, color: p.isProblem ? .red : p.isCompleted ? .secondary : .yellow) }
                }
                HStack(spacing: 8) {
                    Label(p.readyText, systemImage: "checkmark.circle")
                    Label(shortAge(p.created), systemImage: "clock")
                    if p.restarts > 0 { Label("\(p.restarts)", systemImage: "arrow.counterclockwise").foregroundStyle(p.restarts >= 5 ? Color.orange : .secondary) }
                    if let img = p.images.first { Text(img.split(separator: "/").last.map(String.init) ?? img).lineLimit(1).truncationMode(.middle) }
                }
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
                .labelStyle(TightLabel())
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 4)
        .background(hover ? DS.hover : .clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .help("\(p.ns)/\(p.name)\n\(p.status) · ready \(p.readyText) · \(p.restarts) restarts\nNode: \(p.node)\n\(p.images.joined(separator: "\n"))\nClick: details · Double-click: logs in terminal")
    }
}

struct KubeCronJobRow: View {
    let c: KubeCronJob
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: c.suspended ? "pause.circle" : c.active > 0 ? "play.circle.fill" : c.lastRunFailed ? "xmark.circle.fill" : "checkmark.circle")
                .font(.system(size: 11)).padding(.top, 2)
                .foregroundStyle(c.suspended ? Color.secondary : c.active > 0 ? .blue : c.lastRunFailed ? .orange : .green)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(c.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Pill(text: CronText.describe(c.schedule), color: .purple)
                    if c.suspended { Pill(text: "suspended", color: .secondary) }
                    if let t = CronText.tag(c.name) { Pill(text: t, color: tagColor(t)) }
                }
                HStack(spacing: 8) {
                    Text(c.ns)
                    Text("last \(shortAge(c.lastSchedule)) ago")
                    if c.lastRunFailed { Text("last success \(shortAge(c.lastSuccess)) ago").foregroundStyle(.orange) }
                    if c.active > 0 { Text("\(c.active) running").foregroundStyle(.blue) }
                }
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 4)
        .help("\(c.ns)/\(c.name)\nSchedule: \(c.schedule) (\(CronText.describe(c.schedule)))")
    }
}

private struct PodDetail: View {
    let pod: KubePod
    let model: CloudModel
    let actions: PanelActions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SessionBadge(symbol: "circle.hexagongrid.fill", color: pod.isProblem ? "red" : pod.isRunning ? "green" : "gray", size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pod.name).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                    Text("\(pod.ns) · \(pod.status)").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                FactRow(k: "Ready", v: pod.readyText)
                FactRow(k: "Restarts", v: "\(pod.restarts)")
                FactRow(k: "Age", v: shortAge(pod.created))
                FactRow(k: "Node", v: pod.node)
                FactRow(k: "Owner", v: pod.owner)
                ForEach(Array(pod.containers.enumerated()), id: \.offset) { i, c in
                    FactRow(k: "Container \(i + 1)", v: "\(c.image)\(c.reason.isEmpty ? "" : "  (\(c.reason))")  ready \(c.ready ? "yes" : "no") · \(c.restarts) restarts")
                }
                if let w = model.workloads.first(where: { $0.ns == pod.ns && pod.name.hasPrefix($0.name + "-") }) {
                    FactRow(k: w.kind, v: "\(w.name)  \(w.ready)/\(w.desired) ready")
                }
            }
            .font(.system(size: 11.5))
            let ev = model.events.filter { $0.object.hasSuffix("/" + pod.name) }
            if !ev.isEmpty {
                Text("Warnings").font(.system(size: 11, weight: .semibold))
                ForEach(ev) { e in Text("\(e.reason): \(e.message)").font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(2) }
            }
            HStack {
                Button("Logs") { actions.send(model.logsCommand(pod)); dismiss() }
                if pod.restarts > 0 { Button("Previous Logs") { actions.send(model.logsCommand(pod, follow: false, previous: true)); dismiss() } }
                Button("Describe") { actions.send(model.describeCommand(pod)); dismiss() }
                Button("Copy Exec Command") { actions.copy(model.execCommand(pod)) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

// MARK: - AWS

struct AWSPanel: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var tab: TabItem
    @ObservedObject var window: WindowModel
    @State private var toast: String?

    private var actions: PanelActions { PanelActions(tab: tab, window: window) { flash($0) } }
    private var s: Session { tab.session }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "AWS", subtitle: model.isSSM ? "SSM · \(s.host)" : (model.host.isEC2 ? "EC2 · \(model.host.imds["instance-id"] ?? "")" : s.subtitle)) {
                if model.loading { ProgressView().controlSize(.mini) }
                Button { model.reloadCron() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(HoverButtonStyle()).help("Refresh").accessibilityLabel("Refresh")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let e = model.error { Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.orange) }
                    if model.isSSM { ssmCard }
                    instanceCard
                    if let c = model.eksCluster { card("EKS", icon: "circle.hexagongrid") {
                        FactRow(k: "Cluster", v: c)
                        FactRow(k: "Context", v: model.context)
                    } }
                    if model.isSSM {
                        ScheduledJobsSection(model: model, send: actions.send, copy: actions.copy)
                    }
                    if !model.isSSM, !model.host.isEC2, model.host.awsIdentity == nil, model.lastUpdate != nil {
                        Text("This server doesn't look like an AWS instance (no instance metadata, no AWS CLI).")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
            }
            Toast(text: toast)
        }
        .onAppear { model.appear(.other) }
        .onDisappear { model.disappear(.other) }
    }

    private var ssmCard: some View {
        card("Session Manager", icon: "cloud") {
            FactRow(k: "Target", v: s.host)
            FactRow(k: "Region", v: s.ssm.region.ifEmpty("default"))
            FactRow(k: "Profile", v: s.ssm.profile.ifEmpty("default"))
            FactRow(k: "Shell", v: s.ssm.shellCommand.ifEmpty("default document"))
            FactRow(k: "You are", v: model.localIdentity ?? "…")
        } footer: {
            HStack {
                Button("Copy Start Command") { actions.copy(startCommand) }
                Button("Port Forward…") { window.sidebarPane = .tunnels }
                    .help("Add a tunnel in the Tunnels panel and pick this session; SSM port forwarding is used.")
            }
        }
    }

    private var instanceCard: some View {
        card("Instance", icon: "server.rack") {
            FactRow(k: "Hostname", v: model.host.hostname)
            FactRow(k: "OS", v: model.host.os)
            FactRow(k: "Uptime", v: model.host.uptime)
            if model.host.isEC2 {
                FactRow(k: "Instance", v: "\(model.host.imds["instance-id"] ?? "")  \(model.host.imds["instance-type"] ?? "")")
                FactRow(k: "Zone", v: model.host.imds["placement/availability-zone"] ?? "")
                FactRow(k: "Private IP", v: model.host.imds["local-ipv4"] ?? "")
                FactRow(k: "AMI", v: model.host.imds["ami-id"] ?? "")
            }
            if let id = model.host.awsIdentity { FactRow(k: "Server IAM", v: id) }
        }
    }

    private var startCommand: String {
        ([ "aws" ] + SSMCommand.terminalArgs(s).map(SSHCommand.shellQuote)).joined(separator: " ")
    }

    private func card<C: View>(_ title: String, icon: String, @ViewBuilder _ body: () -> C) -> some View {
        card(title, icon: icon, body) { EmptyView() }
    }

    private func card<C: View, F: View>(_ title: String, icon: String, @ViewBuilder _ body: () -> C, @ViewBuilder footer: () -> F) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.system(size: 11.5, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) { body() }.font(.system(size: 11))
            footer().controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { if toast == s { toast = nil } } }
    }
}

// MARK: - Scheduled jobs (cron + systemd timers)

struct ScheduledJobsSection: View {
    @ObservedObject var model: CloudModel
    let send: (String) -> Void
    let copy: (String) -> Void
    @AppStorage("cron.open") private var open = true
    @AppStorage("cron.showSystemTimers") private var showSystem = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary).frame(width: 10)
                Image(systemName: "calendar.badge.clock").font(.system(size: 11)).foregroundStyle(.purple)
                Text("Scheduled jobs").font(.system(size: 11.5, weight: .semibold))
                if failedTimers > 0 { Circle().fill(.red).frame(width: 6, height: 6) }
                Spacer()
                if model.cronsLoaded != nil {
                    Text("\(model.crons.count) cron · \(appTimers.count) timers").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary)
                }
                Button { model.reloadCron() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                    .buttonStyle(HoverButtonStyle()).help("Reload scheduled jobs").accessibilityLabel("Reload scheduled jobs")
            }
            .contentShape(Rectangle())
            .onTapGesture { open.toggle() }
            if open { content }
        }
        .onAppear { model.appear(.cron) }
        .onDisappear { model.disappear(.cron) }
    }

    private var appTimers: [SystemTimer] { model.timers.filter { !$0.isSystem || $0.failed } }
    private var failedTimers: Int { model.timers.filter(\.failed).count }

    @ViewBuilder private var content: some View {
        if model.cronsLoaded == nil {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Reading crontabs and timers…") }
                .font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 16)
        } else {
            if model.crons.isEmpty && model.timers.isEmpty {
                Text("No cron jobs or systemd timers found.").font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 16)
            }
            ForEach(model.crons.sorted { ($0.tag == nil ? 1 : 0, $0.source, $0.schedule) < ($1.tag == nil ? 1 : 0, $1.source, $1.schedule) }) { c in
                CronRow(c: c)
                    .contextMenu {
                        Button("Copy Command") { copy(c.command) }
                        Button("Copy Line") { copy("\(c.schedule) \(c.command)") }
                        if c.source == "crontab" { Button("Show Crontab in Terminal") { send("crontab -l") } }
                        else if c.source.hasPrefix("/") { Button("Show File in Terminal") { send("cat \(SSHCommand.shellQuote(c.source))") } }
                    }
            }
            ForEach(showSystem ? model.timers : appTimers) { t in
                TimerRow(t: t)
                    .contextMenu {
                        Button("Status in Terminal") { send("systemctl status --no-pager \(SSHCommand.shellQuote(t.activates))") }
                        Button("Recent Runs in Terminal") { send("journalctl -u \(SSHCommand.shellQuote(t.activates)) -n 50 --no-pager") }
                        Button("Copy Unit Name") { copy(t.unit) }
                    }
            }
            HStack(spacing: 10) {
                if model.timers.count > appTimers.count {
                    Button(showSystem ? "Hide OS timers" : "Show \(model.timers.count - appTimers.count) OS timers") { showSystem.toggle() }
                        .buttonStyle(.link)
                }
                if let n = model.cronNote { Text(n).foregroundStyle(.tertiary) }
            }
            .font(.system(size: 10.5)).padding(.leading, 16)
        }
    }
}

private struct CronRow: View {
    let c: CronEntry
    @State private var hover = false
    var body: some View {
        let cmd = CronText.redact(c.command)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(.purple).padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Pill(text: CronText.describe(c.schedule), color: .purple)
                    if let t = c.tag { Pill(text: t, color: tagColor(t)) }
                    Text(cmd).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 8) {
                    Text(c.user)
                    Text(c.source)
                    if let r = c.lastRun { Text("last ran \(r)") }
                }
                .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 16).padding(.vertical, 3)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .help("\(c.schedule)  (\(CronText.describe(c.schedule)))\nUser: \(c.user) · \(c.source)\(c.lastRun.map { "\nLast ran: \($0)" } ?? "")\n\n\(cmd)")
    }
}

private struct TimerRow: View {
    let t: SystemTimer
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: t.failed ? "xmark.circle.fill" : "timer").font(.system(size: 10))
                .foregroundStyle(t.failed ? Color.red : .teal).padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(t.unit.replacingOccurrences(of: ".timer", with: "")).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                    if t.failed { Pill(text: "last run failed", color: .red) }
                    if let tag = CronText.tag(t.unit) { Pill(text: tag, color: tagColor(tag)) }
                }
                HStack(spacing: 8) {
                    if !t.next.isEmpty { Text("next in \(t.next)") }
                    if !t.passed.isEmpty { Text("last \(t.passed) ago") }
                }
                .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 16).padding(.vertical, 3)
        .help("\(t.unit) → \(t.activates)")
    }
}
