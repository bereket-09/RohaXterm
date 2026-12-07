import AppKit
import SwiftUI

// MARK: - Last-known server facts

/// The last stats seen for each server (OS, memory, disk…), so customer pages
/// show real information for servers that are not connected right now.
/// Stored in ~/Library/Application Support/TermDeck/hostfacts.json.
struct HostFact: Codable, Hashable {
    var os = ""
    var hostname = ""
    var ip = ""
    var cores: Int?
    var memTotal: Double?
    var memUsed: Double?
    var diskPercent: Double?
    var uptime: TimeInterval?
    var updated = Date()
}

@MainActor
final class HostFacts: ObservableObject {
    static let shared = HostFacts()
    @Published private(set) var facts: [UUID: HostFact] = [:]
    private var lastSave = Date.distantPast
    private var url: URL { SessionStore.supportDir.appendingPathComponent("hostfacts.json") }

    init() {
        if let d = try? Data(contentsOf: url), let f = try? JSONDecoder.iso.decode([UUID: HostFact].self, from: d) { facts = f }
    }

    func update(_ id: UUID, _ s: ServerStats) {
        var f = facts[id] ?? HostFact()
        if !s.os.isEmpty { f.os = s.os }
        if !s.hostname.isEmpty { f.hostname = s.hostname }
        if !s.ip.isEmpty { f.ip = s.ip }
        f.cores = s.cores ?? f.cores
        f.memTotal = s.memTotal ?? f.memTotal
        f.memUsed = s.memUsed ?? f.memUsed
        f.diskPercent = s.diskPercent ?? f.diskPercent
        f.uptime = s.uptime ?? f.uptime
        f.updated = Date()
        facts[id] = f
        if Date().timeIntervalSince(lastSave) > 60 { save() }
    }

    func save() {
        lastSave = Date()
        if let d = try? JSONEncoder.iso.encode(facts) {
            try? d.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Grouping helpers

@MainActor
enum CustomerInfo {
    static func name(_ folder: String) -> String {
        let p = SessionStore.shared.profile(folder)
        return p.displayName.isEmpty ? FolderLabel.clean(folder) : p.displayName
    }

    /// The VPN tag from the profile, else from the folder name.
    static func vpnTag(_ folder: String) -> String? {
        let p = SessionStore.shared.profile(folder)
        if !p.vpn.isEmpty { return p.vpn }
        return FolderLabel.vpnTag(folder)
    }

    /// Sessions grouped by environment subfolder, most critical first.
    static func environments(_ sessions: [Session]) -> [(name: String, env: FolderLabel.Env, items: [Session])] {
        let groups = Dictionary(grouping: sessions) { s in
            s.folder.dropFirst().map(FolderLabel.clean).joined(separator: " › ")
        }
        func envOf(_ s: Session) -> FolderLabel.Env {
            for f in s.folder.dropFirst().reversed() where FolderLabel.env(f) != .other { return FolderLabel.env(f) }
            return .other
        }
        func rank(_ e: FolderLabel.Env) -> Int {
            switch e { case .prod: 0; case .dr: 1; case .staging: 2; case .dev: 3; case .other: 4 }
        }
        return groups.map { key, items in
            (key.isEmpty ? "General" : key, items.first.map(envOf) ?? .other,
             items.sorted { SessionLabel.title($0).localizedStandardCompare(SessionLabel.title($1)) == .orderedAscending })
        }
        .sorted { rank($0.env) != rank($1.env) ? rank($0.env) < rank($1.env) : $0.name < $1.name }
    }

    static func liveTab(_ s: Session) -> TabItem? {
        WindowRegistry.all.flatMap(\.tabs).first { $0.session.id == s.id && $0.status == .connected }
    }
}

// MARK: - Customers panel (left)

struct CustomersPanel: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var store = SessionStore.shared
    @ObservedObject var vpn = VPNMonitor.shared
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Customers", subtitle: "\(store.customerFolders.count) customers")
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField("Filter customers", text: $query).textFieldStyle(.plain).font(.system(size: 12))
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 10).padding(.bottom, 6)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filtered, id: \.self) { f in
                        CustomerRow(folder: f, selected: model.customerPage == f && model.activeID == nil)
                            .onTapGesture { model.openCustomer(f) }
                    }
                }
                .padding(.horizontal, 6)
            }
        }
    }

    private var filtered: [String] {
        let q = query.lowercased()
        return store.customerFolders.filter { q.isEmpty || CustomerInfo.name($0).lowercased().contains(q) || $0.lowercased().contains(q) }
    }
}

struct CustomerRow: View {
    let folder: String
    let selected: Bool
    @ObservedObject var store = SessionStore.shared
    @State private var hover = false

    var body: some View {
        let sessions = store.sessions(ofCustomer: folder)
        let live = sessions.filter { CustomerInfo.liveTab($0) != nil }.count
        HStack(spacing: 9) {
            FolderIcon(path: [folder], meta: store.meta([folder]), open: false, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(CustomerInfo.name(folder)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    if let t = CustomerInfo.vpnTag(folder) { VPNChip(tag: t) }
                }
                Text("\(sessions.count) server\(sessions.count == 1 ? "" : "s")\(live > 0 ? " · \(live) connected" : "")")
                    .font(.system(size: 10.5)).foregroundStyle(live > 0 ? Color.green : .secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(selected ? DS.selected : hover ? DS.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

// MARK: - Customer page (main area)

struct CustomerPage: View {
    let folder: String
    @ObservedObject var model: WindowModel
    @ObservedObject var store = SessionStore.shared
    @ObservedObject var facts = HostFacts.shared
    @ObservedObject var vpn = VPNMonitor.shared
    @Environment(\.openWindow) private var openWindow
    @State private var editing = false
    @State private var appearance = false
    @State private var notes = ""
    @State private var notesDirty = false
    @State private var recent: [ActivityEvent] = []
    @State private var tickets: [(key: String, last: Date, count: Int)] = []

    var profile: CustomerProfile { store.profile(folder) }
    var sessions: [Session] { store.sessions(ofCustomer: folder) }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    healthStrip
                    if geo.size.width > 980 {
                        HStack(alignment: .top, spacing: 18) {
                            servers.frame(maxWidth: .infinity)
                            sideColumn.frame(width: 320)
                        }
                    } else {
                        servers
                        sideColumn
                    }
                }
                .padding(24)
                .frame(maxWidth: 1400, alignment: .leading)
            }
        }
        .background(DS.canvas)
        .onAppear(perform: load)
        .onChange(of: folder) { _, _ in load() }
        .onReceive(NotificationCenter.default.publisher(for: ActivityStore.didChange)) { _ in loadActivity() }
        .sheet(isPresented: $editing) { CustomerEditor(folder: folder, profile: profile) }
        .sheet(isPresented: $appearance) { FolderAppearanceSheet(path: [folder], meta: store.meta([folder])) }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            FolderIcon(path: [folder], meta: store.meta([folder]), open: false, size: 58)
            VStack(alignment: .leading, spacing: 4) {
                Text(CustomerInfo.name(folder)).font(.system(size: 26, weight: .bold))
                HStack(spacing: 10) {
                    let envs = CustomerInfo.environments(sessions)
                    Text("\(sessions.count) servers · \(envs.count) environment\(envs.count == 1 ? "" : "s")")
                    let live = sessions.filter { CustomerInfo.liveTab($0) != nil }.count
                    if live > 0 { Label("\(live) connected", systemImage: "circle.fill").foregroundStyle(.green).labelStyle(TightLabel()) }
                    if !profile.ticketPrefixes.isEmpty {
                        Text(profile.ticketPrefixes).font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 1).background(Color.blue.opacity(0.12), in: Capsule())
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            vpnCard
            Menu {
                Button("Edit Profile…") { editing = true }
                Button("Logo, Icon & Color…") { appearance = true }
                Button("New Session for \(CustomerInfo.name(folder))…") { model.editing = .blank(folder: [folder]) }
                Divider()
                Button("Customer Activity…") { ActivityRouter.shared.customerFilter = FolderLabel.clean(folder); openWindow(id: "activity") }
                Button("Show in Session Tree") {
                    TreeState.shared.expanded.insert(FolderNode.key([folder]))
                    model.sidebarPane = .sessions; model.showSidebar = true
                }
            } label: { Label("Actions", systemImage: "ellipsis.circle") }
                .fixedSize()
            Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
        }
    }

    @ViewBuilder private var vpnCard: some View {
        if let tag = CustomerInfo.vpnTag(folder) {
            let provider = VPNProvider.matching(tag: tag)
            let st = provider.flatMap { vpn.status($0.id) }
            HStack(spacing: 8) {
                Image(systemName: st?.state == .connected ? "lock.shield.fill" : "lock.shield")
                    .font(.system(size: 18)).foregroundStyle(st?.state == .connected ? Color.green : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(provider?.name ?? tag).font(.system(size: 12, weight: .semibold))
                    Text(st?.state.label ?? "Client not found").font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                if let st, vpn.canToggle(st) {
                    Toggle("", isOn: Binding(get: { st.state == .connected || st.state == .connecting }, set: { _ in vpn.toggle(st) }))
                        .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                } else if let p = provider {
                    Button("Open") { vpn.openApp(p) }.controlSize(.small)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(DS.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(st?.state == .connected ? Color.green.opacity(0.4) : DS.hairline))
        }
    }

    // MARK: Health

    private var healthStrip: some View {
        let known = sessions.compactMap { s in facts.facts[s.id].map { (s, $0) } }
        let diskWarn = known.filter { ($0.1.diskPercent ?? 0) >= 85 }.sorted { ($0.1.diskPercent ?? 0) > ($1.1.diskPercent ?? 0) }
        let memWarn = known.filter { f in
            guard let t = f.1.memTotal, let u = f.1.memUsed, t > 0 else { return false }
            return u / t >= 0.9
        }
        let live = sessions.filter { CustomerInfo.liveTab($0) != nil }
        return HStack(spacing: 0) {
            stat("Servers", "\(sessions.count)", "server.rack", .accentColor)
            div
            stat("Connected now", "\(live.count)", "bolt.horizontal.fill", live.isEmpty ? .secondary : .green)
            div
            stat("Known OS / facts", "\(known.count) of \(sessions.count)", "info.circle", .secondary)
            div
            VStack(alignment: .leading, spacing: 3) {
                Text("WARNINGS").font(.system(size: 9.5, weight: .bold)).kerning(0.5).foregroundStyle(.secondary)
                if diskWarn.isEmpty && memWarn.isEmpty {
                    Label(known.isEmpty ? "Connect to a server to collect its health" : "No disk or memory warnings", systemImage: "checkmark.circle")
                        .font(.system(size: 12)).foregroundStyle(known.isEmpty ? .secondary : Color.green)
                } else {
                    ForEach(diskWarn.prefix(2), id: \.0.id) { s, f in
                        Label("Disk \(Int(f.diskPercent ?? 0))% on \(SessionLabel.title(s))", systemImage: "externaldrive.fill.badge.exclamationmark")
                            .font(.system(size: 11.5)).foregroundStyle(.orange).lineLimit(1)
                    }
                    ForEach(memWarn.prefix(2), id: \.0.id) { s, _ in
                        Label("Memory ≥90% on \(SessionLabel.title(s))", systemImage: "memorychip")
                            .font(.system(size: 11.5)).foregroundStyle(.orange).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 66)
        .background(DS.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(DS.hairline))
    }

    private var div: some View { Rectangle().fill(DS.hairline).frame(width: 1, height: 36) }

    private func stat(_ label: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(tint)
                Text(label.uppercased()).font(.system(size: 9.5, weight: .bold)).kerning(0.5).foregroundStyle(.secondary)
            }
            Text(value).font(.system(size: 17, weight: .semibold).monospacedDigit())
        }
        .padding(.horizontal, 16).frame(maxWidth: 190, alignment: .leading)
    }

    // MARK: Servers by environment

    private var servers: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(CustomerInfo.environments(sessions), id: \.name) { group in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 7) {
                        if let st = FolderLabel.envStyle(group.env) {
                            Image(systemName: st.symbol).foregroundStyle(st.color).font(.system(size: 12))
                        } else {
                            Image(systemName: "folder").foregroundStyle(.secondary).font(.system(size: 12))
                        }
                        Text(group.name).font(.system(size: 13, weight: .semibold))
                        Text("\(group.items.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                        Spacer()
                        Button("Connect All") { group.items.forEach(model.open) }
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                    .padding(.horizontal, 12).frame(height: 34)
                    Rectangle().fill(DS.hairline).frame(height: 1)
                    ForEach(group.items) { s in
                        ServerRow(session: s, fact: facts.facts[s.id], model: model)
                        if s.id != group.items.last?.id { Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, 44) }
                    }
                }
                .background(DS.panel, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(DS.hairline))
            }
            if sessions.isEmpty {
                Text("No servers yet.").foregroundStyle(.secondary)
                Button("Add a Server…") { model.editing = .blank(folder: [folder]) }
            }
        }
    }

    // MARK: Side column

    private var sideColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            card("Notes") {
                TextEditor(text: $notes)
                    .font(.system(size: 12))
                    .frame(minHeight: 110)
                    .scrollContentBackground(.hidden)
                    .onChange(of: notes) { _, v in notesDirty = v != profile.notes }
                HStack {
                    Text("Markdown is fine. Saved with the customer profile.").font(.system(size: 10)).foregroundStyle(.tertiary)
                    Spacer()
                    Button("Save") {
                        var p = profile; p.notes = notes; store.setProfile(p, for: folder); notesDirty = false
                    }
                    .disabled(!notesDirty).controlSize(.small)
                }
            }
            if !profile.contacts.isEmpty {
                card("Contacts") {
                    Text(profile.contacts).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            let links = parsedLinks
            if !links.isEmpty {
                card("Links") {
                    ForEach(links, id: \.1) { title, url in
                        Button { NSWorkspace.shared.open(url) } label: {
                            Label(title, systemImage: "link").font(.system(size: 12)).lineLimit(1)
                        }
                        .buttonStyle(.link)
                        .help(url.absoluteString)
                    }
                }
            }
            card("Related tickets") {
                if tickets.isEmpty {
                    Text("Add a ticket key to any event in Activity (e.g. \(profile.ticketPrefixes.split(separator: ",").first.map { "\($0.trimmingCharacters(in: .whitespaces))-123" } ?? "OPS-248")) and it shows up here.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                ForEach(tickets, id: \.key) { t in
                    Button {
                        ActivityRouter.shared.customerFilter = FolderLabel.clean(folder)
                        ActivityRouter.shared.textFilter = t.key
                        openWindow(id: "activity")
                    } label: {
                        HStack {
                            Text(t.key).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(.blue)
                            Spacer()
                            Text("\(t.count) event\(t.count == 1 ? "" : "s") · \(t.last.formatted(.relative(presentation: .named)))")
                                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            card("Recent activity") {
                if recent.isEmpty { Text("Nothing recorded for this customer yet.").font(.system(size: 11)).foregroundStyle(.secondary) }
                ForEach(recent) { e in ActivityRow(event: e, selected: false).padding(.horizontal, -14) }
                if !recent.isEmpty {
                    Button("Open full history") {
                        ActivityRouter.shared.customerFilter = FolderLabel.clean(folder)
                        openWindow(id: "activity")
                    }
                    .buttonStyle(.link).font(.system(size: 11))
                }
            }
        }
    }

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10, weight: .bold)).kerning(0.6).foregroundStyle(.secondary)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(DS.hairline))
    }

    /// "Title | https://…" or a bare URL per line; only http(s) links are shown.
    private var parsedLinks: [(String, URL)] {
        profile.links.split(separator: "\n").compactMap { raw in
            let parts = raw.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let urlText = parts.last ?? ""
            guard let u = URL(string: urlText), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            return (parts.count == 2 ? parts[0] : (u.host ?? urlText), u)
        }
    }

    // MARK: Data

    private func load() {
        notes = profile.notes
        notesDirty = false
        loadActivity()
    }

    private func loadActivity() {
        let name = FolderLabel.clean(folder)
        let prefixes = profile.ticketPrefixes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }.filter { !$0.isEmpty }
        Task.detached {
            var q = ActivityQuery(); q.customer = name; q.limit = 12
            let ev = ActivityStore.shared.query(q)
            var all = ActivityQuery(); all.customer = name; all.limit = 2000
            var counts: [String: (Date, Int)] = [:]
            for e in ActivityStore.shared.query(all) {
                var keys = Set<String>()
                if !e.ticket.isEmpty { keys.insert(e.ticket.uppercased()) }
                for p in prefixes {
                    let re = try? NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: p))-\\d+\\b", options: [.caseInsensitive])
                    let text = e.note + " " + e.detail + " " + e.title
                    for m in re?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
                        if let r = Range(m.range, in: text) { keys.insert(String(text[r]).uppercased()) }
                    }
                }
                for k in keys {
                    let c = counts[k]
                    counts[k] = (max(c?.0 ?? .distantPast, e.time), (c?.1 ?? 0) + 1)
                }
            }
            let t = counts.map { (key: $0.key, last: $0.value.0, count: $0.value.1) }.sorted { $0.last > $1.last }
            await MainActor.run { recent = ev; tickets = Array(t.prefix(12)) }
        }
    }
}

struct ServerRow: View {
    let session: Session
    let fact: HostFact?
    @ObservedObject var model: WindowModel
    @Environment(\.openWindow) private var openWindow
    @State private var hover = false
    @ObservedObject private var live = LiveStatus.shared

    var body: some View {
        let tab = live.entry(session.id)?.connected == true ? CustomerInfo.liveTab(session) : nil
        HStack(spacing: 10) {
            SessionBadge(symbol: session.symbol, color: session.color.isEmpty ? SessionLabel.envColor(session) : session.color, size: 24, os: session.osLogo)
                .overlay(alignment: .bottomTrailing) {
                    if tab != nil { Circle().fill(.green).frame(width: 8, height: 8).overlay(Circle().stroke(DS.panel, lineWidth: 2)).offset(x: 3, y: 3) }
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(SessionLabel.title(session)).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    ForEach(session.tags, id: \.self) { t in
                        Text(t).font(.system(size: 9.5, weight: .medium))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }
                HStack(spacing: 6) {
                    Text(session.subtitle).font(.system(size: 10.5, design: .monospaced))
                    if !session.jumpHost.isEmpty { Text("via \(session.jumpHost)").font(.system(size: 10.5)) }
                }
                .foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(minWidth: 180, alignment: .leading)
            Spacer(minLength: 8)
            factsView(tab)
            HStack(spacing: 4) {
                Button { model.open(session) } label: { Text(tab == nil ? "Connect" : "New Tab") }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                if session.kind == .ssh {
                    Button { var s = session; s.kind = .sftp; s.id = UUID(); model.open(s) } label: { Image(systemName: "folder") }
                        .controlSize(.small).help("Open SFTP browser").accessibilityLabel("Open SFTP browser")
                }
                Menu {
                    if let t = tab { Button("Go to Open Tab") { model.select(t.id) } }
                    Button("Edit Session…") { model.editing = session }
                    Button("Connection History…") {
                        ActivityRouter.shared.sessionFilter = (session.id, session.name)
                        openWindow(id: "activity")
                    }
                    Button("Copy Host") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session.host, forType: .string) }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if let t = tab { model.select(t.id) } else { model.open(session) } }
    }

    @ViewBuilder private func factsView(_ tab: TabItem?) -> some View {
        HStack(spacing: 12) {
            if tab != nil { LiveBadges(entry: live.entry(session.id)) }
            if let f = fact {
                if !f.os.isEmpty {
                    Text(f.os.replacingOccurrences(of: " LTS", with: "")).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: 140, alignment: .trailing)
                }
                if let d = f.diskPercent {
                    HStack(spacing: 4) {
                        MeterBar(fraction: d / 100, width: 34)
                        Text("\(Int(d))%").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(d >= 85 ? .orange : .secondary)
                    }
                    .help("Disk / used")
                }
                Text(tab != nil ? "live" : f.updated.formatted(.relative(presentation: .numeric)))
                    .font(.system(size: 10)).foregroundStyle(tab != nil ? Color.green : Color.secondary.opacity(0.7))
                    .frame(width: 70, alignment: .trailing)
            } else if let used = session.lastUsed {
                Text("used \(used.formatted(.relative(presentation: .numeric)))").font(.system(size: 10)).foregroundStyle(.tertiary)
            } else {
                Text("never connected").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
    }
}

// MARK: - Profile editor

struct CustomerEditor: View {
    let folder: String
    @State var profile: CustomerProfile
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                FolderIcon(path: [folder], meta: SessionStore.shared.meta([folder]), open: false, size: 36)
                VStack(alignment: .leading) {
                    Text("Customer profile").font(.headline)
                    Text("Folder: \(folder)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(18)
            Form {
                TextField("Display name", text: $profile.displayName, prompt: Text(FolderLabel.clean(folder)))
                TextField("VPN", text: $profile.vpn, prompt: Text(FolderLabel.vpnTag(folder) ?? "e.g. FortiClient, WARP, WireGuard"))
                TextField("Ticket prefixes", text: $profile.ticketPrefixes, prompt: Text("e.g. OPS, NMB (comma-separated)"))
                Section("Contacts") {
                    TextEditor(text: $profile.contacts).font(.system(size: 12)).frame(height: 70)
                }
                Section {
                    TextEditor(text: $profile.links).font(.system(size: 12, design: .monospaced)).frame(height: 70)
                } header: { Text("Links") } footer: { Text("One per line: “Runbook | https://…” or just a URL.") }
                Section("Notes") {
                    TextEditor(text: $profile.notes).font(.system(size: 12)).frame(height: 110)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { SessionStore.shared.setProfile(profile, for: folder); dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 560, height: 640)
    }
}

// MARK: - Self-test (`TermDeck --customers-selftest`)

enum CustomersSelfTest {
    @MainActor static func run() -> Int32 {
        var ok = true
        func check(_ n: String, _ c: Bool) { print((c ? "PASS " : "FAIL ") + n); ok = ok && c }
        func s(_ name: String, _ folder: [String]) -> Session { var x = Session(name: name, kind: .ssh, host: "10.0.0.\(name.count)", port: 22, username: "u"); x.folder = folder; return x }
        let c = "NMB Bank  [VPN: Cisco]"
        let list = [s("App 1", [c, "PROD"]), s("App 2", [c, "PROD"]), s("DR app", [c, "PROD DR"]), s("Lab box", [c, "DEV / LAB"]),
                    s("Stage", [c, "STAGING"]), s("Jump", [c])]
        let envs = CustomerInfo.environments(list)
        check("environments ordered PROD, DR, STAGING, DEV, General", envs.map(\.name) == ["PROD", "PROD DR", "STAGING", "DEV / LAB", "General"])
        check("PROD group has 2 servers", envs.first?.items.count == 2)
        check("customer name strips VPN tag", FolderLabel.clean(c) == "NMB Bank")
        check("VPN tag read from folder name", FolderLabel.vpnTag(c) == "Cisco")

        var p = CustomerProfile(); p.created = Date(timeIntervalSince1970: 1_790_000_000); p.displayName = "NMB Bank Ltd"; p.ticketPrefixes = "NMB"; p.links = "Runbook | https://wiki.example/nmb"
        let data = try? JSONEncoder.iso.encode(p)
        let back = data.flatMap { try? JSONDecoder.iso.decode(CustomerProfile.self, from: $0) }
        check("profile round-trips", back == p)

        let oldLibrary = #"{"version":1,"folders":[["X"]],"sessions":[{"id":"9F0B8C1E-2C2A-4C49-9B7E-2D2B9B8F0A11","name":"a","kind":"ssh","host":"h"}]}"#
        let lib = try? JSONDecoder.iso.decode(SessionLibrary.self, from: Data(oldLibrary.utf8))
        check("older library files still load (no customers / tags yet)", lib?.sessions.first?.tags == [] && lib?.customers.isEmpty == true)

        var withTags = list[0]; withTags.tags = ["db", "primary"]
        let tagData = try? JSONEncoder.iso.encode(withTags)
        check("session tags persist", (tagData.flatMap { try? JSONDecoder.iso.decode(Session.self, from: $0) })?.tags == ["db", "primary"])

        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }
}
