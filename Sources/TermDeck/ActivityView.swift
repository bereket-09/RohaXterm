import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Lets other parts of the app open the Activity window pre-filtered.
@MainActor
final class ActivityRouter: ObservableObject {
    static let shared = ActivityRouter()
    @Published var sessionFilter: (id: UUID, name: String)?
    @Published var customerFilter: String?
    @Published var textFilter: String?
}

enum TimeRange: String, CaseIterable, Identifiable {
    case today = "Today", week = "7 days", month = "30 days", quarter = "90 days", all = "All time"
    var id: String { rawValue }
    var since: Date? {
        let cal = Calendar.current
        switch self {
        case .today: return cal.startOfDay(for: Date())
        case .week: return cal.date(byAdding: .day, value: -7, to: Date())
        case .month: return cal.date(byAdding: .day, value: -30, to: Date())
        case .quarter: return cal.date(byAdding: .day, value: -90, to: Date())
        case .all: return nil
        }
    }
}

@MainActor
final class ActivityViewModel: ObservableObject {
    @Published var text = "" { didSet { reloadSoon() } }
    @Published var range: TimeRange = .week { didSet { reload() } }
    @Published var kinds: Set<ActivityEvent.Kind> = [] { didSet { reload() } }
    @Published var customer = "" { didSet { reload() } }
    @Published var failuresOnly = false { didSet { reload() } }
    @Published var session: (id: UUID, name: String)? { didSet { reload() } }
    @Published private(set) var events: [ActivityEvent] = []
    @Published private(set) var customers: [String] = []
    @Published var selection: Int64?

    private var observer: NSObjectProtocol?
    private var pending: DispatchWorkItem?

    init() {
        observer = NotificationCenter.default.addObserver(forName: ActivityStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadSoon() }
        }
        reload()
    }

    var query: ActivityQuery {
        ActivityQuery(text: text, kinds: kinds, customer: customer, sessionID: session?.id, failuresOnly: failuresOnly, since: range.since)
    }

    func reloadSoon() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    func reload() {
        let q = query
        Task.detached {
            let ev = ActivityStore.shared.query(q)
            let cs = ActivityStore.shared.customers()
            await MainActor.run { self.events = ev; self.customers = cs }
        }
    }

    var selected: ActivityEvent? { events.first { $0.id == selection } }

    var byDay: [(day: Date, items: [ActivityEvent])] {
        let cal = Calendar.current
        let g = Dictionary(grouping: events) { cal.startOfDay(for: $0.time) }
        return g.keys.sorted(by: >).map { ($0, g[$0]!) }
    }

    // Summary for the current filter.
    var connections: Int { events.filter { $0.kind == .connection && ($0.action == "connect" || $0.action == "reconnect") }.count }
    var failures: Int { events.filter { $0.status == .failed }.count }
    var bytes: Int64 { events.filter { $0.kind == .file && $0.status == .ok }.compactMap(\.bytes).reduce(0, +) }
    var connectedTime: TimeInterval {
        events.filter { $0.kind == .connection && ["close", "disconnect", "drop"].contains($0.action) }.compactMap(\.duration).reduce(0, +)
    }

    // MARK: Export

    func export(markdown: Bool) {
        let p = NSSavePanel()
        p.nameFieldStringValue = "RohaXterm activity \(TabItem.stamp()).\(markdown ? "md" : "csv")"
        p.allowedContentTypes = [markdown ? UTType(filenameExtension: "md") ?? .plainText : .commaSeparatedText]
        guard p.runModal() == .OK, let url = p.url else { return }
        let text = markdown ? Self.markdown(events, title: exportTitle) : Self.csv(events)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private var exportTitle: String {
        var parts = ["Activity", range.rawValue.lowercased()]
        if !customer.isEmpty { parts.append("customer \(customer)") }
        if let s = session { parts.append("session \(s.name)") }
        return parts.joined(separator: " · ")
    }

    static let timeFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()

    static func csv(_ ev: [ActivityEvent]) -> String {
        // Quote, and stop spreadsheets from running a cell that starts with = + - @ as a formula.
        func q(_ s: String) -> String {
            let safe = s.first.map { "=+-@\t\r".contains($0) } == true ? "'" + s : s
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var out = "time,type,action,status,customer,session,host,protocol,title,detail,duration_s,bytes,ticket,note\n"
        for e in ev.reversed() {
            out += [timeFmt.string(from: e.time), e.kind.rawValue, e.action, e.status.rawValue, e.customer, e.sessionName, e.host,
                    e.proto, e.title, e.detail, e.duration.map { String(Int($0)) } ?? "", e.bytes.map(String.init) ?? "",
                    e.ticket, e.note].map(q).joined(separator: ",") + "\n"
        }
        return out
    }

    static func markdown(_ ev: [ActivityEvent], title: String) -> String {
        var out = "# RohaXterm \(title)\n\n_Exported \(timeFmt.string(from: Date())). Activity recorded by RohaXterm on this Mac. Commands typed in terminals are not recorded._\n\n"
        out += "| Time | Customer | Session | Event | Details |\n|---|---|---|---|---|\n"
        for e in ev.reversed() {
            var d = [e.detail.replacingOccurrences(of: "\n", with: " · ")]
            if let du = e.duration { d.append(Activity.formatDuration(du)) }
            if let b = e.bytes { d.append(ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) }
            if !e.ticket.isEmpty { d.append("ticket \(e.ticket)") }
            if !e.note.isEmpty { d.append("note: \(e.note)") }
            let mark = e.status == .failed ? "❌ " : ""
            out += "| \(timeFmt.string(from: e.time)) | \(e.customer) | \(e.sessionName) | \(mark)\(e.title) | \(d.filter { !$0.isEmpty }.joined(separator: " · ").replacingOccurrences(of: "|", with: "\\|")) |\n"
        }
        return out
    }
}

// MARK: - Window

struct ActivityWindow: View {
    @StateObject private var vm = ActivityViewModel()
    @ObservedObject private var router = ActivityRouter.shared
    @State private var confirmClear = false

    var body: some View {
        HStack(spacing: 0) {
            ActivityFilters(vm: vm).frame(width: 220)
            Rectangle().fill(DS.hairline).frame(width: 1)
            VStack(spacing: 0) {
                SummaryStrip(vm: vm)
                Rectangle().fill(DS.hairline).frame(height: 1)
                ActiveNow()
                ActivityTimeline(vm: vm)
                Rectangle().fill(DS.hairline).frame(height: 1)
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").foregroundStyle(.tertiary)
                    Text("Recorded by RohaXterm on this Mac: connections, transfers, tunnels and changes. Commands typed in terminals are not recorded; server-side audit logs are separate.")
                        .lineLimit(2)
                    Spacer()
                }
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            .frame(minWidth: 460)
            if let e = vm.selected {
                Rectangle().fill(DS.hairline).frame(width: 1)
                ActivityInspector(event: e).id(e.id).frame(width: 300)
            }
        }
        .background(DS.panel)
        .frame(minWidth: 880, minHeight: 520)
        .navigationTitle("Activity")
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    Button("Export as Markdown…") { vm.export(markdown: true) }
                    Button("Export as CSV…") { vm.export(markdown: false) }
                } label: { Label("Export", systemImage: "square.and.arrow.up") }
                Button { vm.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Button(role: .destructive) { confirmClear = true } label: { Label("Clear History", systemImage: "trash") }
            }
        }
        .confirmationDialog("Delete all activity history?", isPresented: $confirmClear) {
            Button("Delete All", role: .destructive) { ActivityStore.shared.clearAll(); vm.selection = nil }
        } message: { Text("This removes every recorded event, note and ticket reference from this Mac. It cannot be undone.") }
        .onAppear(perform: applyRoute)
        .onChange(of: router.sessionFilter?.id) { _, _ in applyRoute() }
        .onChange(of: router.customerFilter) { _, _ in applyRoute() }
        .onChange(of: router.textFilter) { _, _ in applyRoute() }
    }

    private func applyRoute() {
        if let s = router.sessionFilter { vm.session = s; vm.range = .all; router.sessionFilter = nil }
        if let c = router.customerFilter { vm.customer = c; router.customerFilter = nil }
        if let t = router.textFilter { vm.text = t; vm.range = .all; router.textFilter = nil }
    }
}

struct ActivityFilters: View {
    @ObservedObject var vm: ActivityViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("Search activity", text: $vm.text).textFieldStyle(.plain).font(.system(size: 12))
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))

                if let s = vm.session {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(Color.accentColor)
                        Text(s.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        Spacer()
                        Button { vm.session = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    .padding(8).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                }

                section("Time") {
                    ForEach(TimeRange.allCases) { r in
                        choice(r.rawValue, selected: vm.range == r) { vm.range = r }
                    }
                }
                section("Type") {
                    choice("Everything", icon: "square.grid.2x2", selected: vm.kinds.isEmpty) { vm.kinds = [] }
                    ForEach(ActivityEvent.Kind.allCases) { k in
                        choice(k.label, icon: k.symbol, selected: vm.kinds.contains(k)) {
                            if vm.kinds.contains(k) { vm.kinds.remove(k) } else { vm.kinds.insert(k) }
                        }
                    }
                    Toggle(isOn: $vm.failuresOnly) { Text("Failures only").font(.system(size: 12)) }
                        .toggleStyle(.checkbox).padding(.top, 4).padding(.leading, 6)
                }
                if !vm.customers.isEmpty {
                    section("Customer") {
                        choice("All customers", selected: vm.customer.isEmpty) { vm.customer = "" }
                        ForEach(vm.customers, id: \.self) { c in
                            choice(c, selected: vm.customer == c) { vm.customer = c }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased()).font(.system(size: 10, weight: .bold)).kerning(0.6).foregroundStyle(.secondary).padding(.bottom, 4)
            content()
        }
    }

    private func choice(_ label: String, icon: String? = nil, selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let icon { Image(systemName: icon).font(.system(size: 11)).frame(width: 16) }
                Text(label).font(.system(size: 12)).lineLimit(1)
                Spacer()
                if selected { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)) }
            }
            .padding(.horizontal, 6).frame(height: 24)
            .foregroundStyle(selected ? Color.accentColor : .primary)
            .background(selected ? DS.selected : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SummaryStrip: View {
    @ObservedObject var vm: ActivityViewModel
    var body: some View {
        HStack(spacing: 0) {
            stat("Connections", "\(vm.connections)", "bolt.horizontal.fill", .accentColor)
            divider
            stat("Failures", "\(vm.failures)", "exclamationmark.triangle.fill", vm.failures > 0 ? .red : .secondary)
            divider
            stat("Time connected", vm.connectedTime > 0 ? Activity.formatDuration(vm.connectedTime) : "—", "clock.fill", .green)
            divider
            stat("Transferred", vm.bytes > 0 ? ByteCountFormatter.string(fromByteCount: vm.bytes, countStyle: .file) : "—", "arrow.up.arrow.down", .cyan)
            divider
            stat("Events", "\(vm.events.count)", "list.bullet", .secondary)
        }
        .frame(height: 62)
        .background(DS.chrome)
    }
    private var divider: some View { Rectangle().fill(DS.hairline).frame(width: 1, height: 34) }
    private func stat(_ label: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(tint)
                Text(label.uppercased()).font(.system(size: 9.5, weight: .bold)).kerning(0.5).foregroundStyle(.secondary)
            }
            Text(value).font(.system(size: 17, weight: .semibold).monospacedDigit()).lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Sessions connected right now, across all windows.
struct ActiveNow: View {
    @State private var tick = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let live = WindowRegistry.all.flatMap(\.tabs).filter { $0.status == .connected && $0.session.kind != .local }
        if !live.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("ACTIVE NOW").font(.system(size: 10, weight: .bold)).kerning(0.6).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(live, id: \.id) { t in
                            HStack(spacing: 7) {
                                SessionBadge(symbol: t.session.symbol, color: t.session.color, size: 20, os: t.session.osLogo)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(t.title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                                    Text(t.connectedAt.map { Activity.formatDuration(tick.timeIntervalSince($0)) } ?? "")
                                        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.25)))
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .onReceive(timer) { tick = $0 }
            Rectangle().fill(DS.hairline).frame(height: 1)
        }
    }
}

struct ActivityTimeline: View {
    @ObservedObject var vm: ActivityViewModel
    static let dayFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "EEEE, d MMMM yyyy"; return f }()
    static let timeFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    var body: some View {
        if vm.events.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 30, weight: .light))
                Text(ActivityStore.shared.isOpen ? "No activity for these filters yet." : "The activity database could not be opened.")
                    .font(.callout)
            }
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(vm.byDay, id: \.day) { group in
                        Section {
                            ForEach(group.items) { e in
                                ActivityRow(event: e, selected: vm.selection == e.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture { vm.selection = vm.selection == e.id ? nil : e.id }
                            }
                        } header: {
                            Text(Calendar.current.isDateInToday(group.day) ? "Today" : Calendar.current.isDateInYesterday(group.day) ? "Yesterday" : Self.dayFmt.string(from: group.day))
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 14).frame(maxWidth: .infinity, alignment: .leading).frame(height: 26)
                                .background(DS.panel)
                        }
                    }
                }
            }
        }
    }
}

struct ActivityRow: View {
    let event: ActivityEvent
    let selected: Bool
    @State private var hover = false

    var tint: Color {
        if event.status == .failed { return .red }
        switch event.kind {
        case .connection: return event.action == "close" || event.action == "disconnect" ? .secondary : .green
        case .file: return .cyan
        case .tunnel: return .purple
        case .terminal: return .orange
        case .admin: return .secondary
        case .ai: return .pink
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(ActivityTimeline.timeFmt.string(from: event.time))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).frame(width: 60, alignment: .leading)
            ZStack {
                Circle().fill(tint.opacity(0.15)).frame(width: 22, height: 22)
                Image(systemName: event.status == .failed ? "xmark" : event.kind.symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(event.title).font(.system(size: 12.5, weight: event.status == .failed ? .semibold : .regular)).lineLimit(1)
                    if !event.ticket.isEmpty {
                        Text(event.ticket).font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.blue.opacity(0.15), in: Capsule()).foregroundStyle(.blue)
                    }
                    if !event.note.isEmpty { Image(systemName: "note.text").font(.system(size: 10)).foregroundStyle(.secondary) }
                }
                HStack(spacing: 6) {
                    if !event.customer.isEmpty { Text(event.customer).foregroundStyle(.secondary) }
                    if !event.host.isEmpty { Text(event.host).font(.system(size: 10.5, design: .monospaced)) }
                    if let d = event.duration, event.kind == .connection || event.kind == .tunnel { Text("· \(Activity.formatDuration(d))") }
                    if let b = event.bytes, b > 0 { Text("· \(ByteCountFormatter.string(fromByteCount: b, countStyle: .file))") }
                }
                .font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
                if event.status == .failed, let reason = event.detail.split(separator: "\n").dropFirst().last {
                    Text(reason).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.red.opacity(0.85)).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(selected ? DS.selected : hover ? DS.hover : .clear)
        .onHover { hover = $0 }
    }
}

struct ActivityInspector: View {
    let event: ActivityEvent
    @State private var note = ""
    @State private var ticket = ""
    @State private var saved = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(event.title).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                    row("When", ActivityViewModel.timeFmt.string(from: event.time))
                    row("Type", "\(event.kind.label) · \(event.action)")
                    row("Result", event.status == .failed ? "Failed" : event.status == .ok ? "OK" : "Info")
                    if !event.customer.isEmpty { row("Customer", event.customer) }
                    if !event.sessionName.isEmpty { row("Session", event.sessionName) }
                    if !event.host.isEmpty { row("Host", event.host) }
                    if !event.proto.isEmpty { row("Protocol", event.proto) }
                    if let d = event.duration { row("Duration", Activity.formatDuration(d)) }
                    if let b = event.bytes { row("Size", ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) }
                }
                .font(.system(size: 11.5))
                if !event.detail.isEmpty {
                    Text(event.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("TICKET").font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(.secondary)
                    TextField("e.g. OPS-248", text: $ticket).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                    Text("NOTE").font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(.secondary).padding(.top, 4)
                    TextEditor(text: $note).font(.system(size: 12)).frame(height: 110)
                        .scrollContentBackground(.hidden)
                        .padding(4).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    HStack {
                        if saved { Label("Saved", systemImage: "checkmark").font(.caption).foregroundStyle(.green) }
                        Spacer()
                        Button("Save") {
                            ActivityStore.shared.update(id: event.id, note: note, ticket: ticket.trimmingCharacters(in: .whitespaces))
                            saved = true
                        }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(note == event.note && ticket == event.ticket)
                    }
                }
                if let path = event.detail.split(separator: "\n").first.map(String.init), path.hasPrefix("/"), path.hasSuffix(".log"),
                   FileManager.default.fileExists(atPath: path) {
                    Button("Show Log File") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                }
                if let sid = event.sessionID, let s = SessionStore.shared.session(sid) {
                    Button("Connect to \(s.name)") {
                        WindowRegistry.all.first?.open(s)
                        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true || $0.title == s.name }?.makeKeyAndOrderFront(nil)
                    }
                }
            }
            .padding(14)
        }
        .onAppear { note = event.note; ticket = event.ticket }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled).lineLimit(2)
        }
    }
}

/// Compact recent-activity list for the Home screen.
struct RecentActivityList: View {
    @State private var events: [ActivityEvent] = []
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("RECENT ACTIVITY").font(.system(size: 10.5, weight: .bold)).kerning(0.6).foregroundStyle(.secondary)
                Spacer()
                Button("Open Activity") { openWindow(id: "activity") }.buttonStyle(.link).font(.system(size: 11))
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            if events.isEmpty {
                Text("Connections, transfers and changes will show up here.").font(.system(size: 11.5)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }
            ForEach(events) { e in ActivityRow(event: e, selected: false) }
        }
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: ActivityStore.didChange)) { _ in load() }
    }

    private func load() {
        Task.detached {
            var q = ActivityQuery(); q.limit = 6
            let ev = ActivityStore.shared.query(q)
            await MainActor.run { events = ev }
        }
    }
}
