import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainWindow: View {
    let request: WindowRequest?
    @StateObject private var model = WindowModel()
    @ObservedObject private var store = SessionStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage("panelWidth") private var savedPanelWidth: Double = 290
    /// Live width while dragging; saved to disk only when the drag ends.
    @State private var dragWidth: Double?
    @AppStorage("aiPanelWidth") private var savedAIWidth: Double = 360
    @State private var aiDragWidth: Double?
    private var aiWidth: Double { aiDragWidth ?? savedAIWidth }
    private var panelWidth: Double { dragWidth ?? savedPanelWidth }

    var body: some View {
        HStack(spacing: 0) {
            if !model.focusMode {
                if settings.useIconRail {
                    IconRail(model: model, newWindow: { openWindow(value: WindowRequest()) })
                }
                if model.showSidebar {
                    SidePanel(model: model, openInNewWindow: openInNewWindow)
                        .frame(width: panelWidth)
                    PanelResizeHandle(width: panelWidth,
                                      onDrag: { dragWidth = $0 },
                                      onEnd: { if let w = dragWidth { savedPanelWidth = w }; dragWidth = nil })
                }
            }
            VStack(spacing: 0) {
                if !model.focusMode {
                    TabStrip(model: model, moveToNewWindow: moveToNewWindow)
                }
                content
                if !model.focusMode, settings.showServerBar, let tab = model.active, let stats = tab.stats {
                    ServerInfoBar(model: stats)
                        .id(tab.id)
                }
            }
            .background(DS.canvas)
            if !model.focusMode, settings.aiOnRight, model.showAI {
                PanelResizeHandle(width: aiWidth, invert: true,
                                  onDrag: { aiDragWidth = $0 },
                                  onEnd: { if let w = aiDragWidth { savedAIWidth = w }; aiDragWidth = nil })
                CopilotPanel(window: model)
                    .frame(width: aiWidth)
                    .frame(maxHeight: .infinity)
                    .background(DS.panel)
                    .clipped()
            }
        }
        .background(DS.panel)
        .navigationTitle(model.active?.title ?? "RohaXterm")
        .toolbar { toolbar }
        .sheet(item: $model.editing) { s in
            SessionEditor(session: s) { saved, connect in
                store.upsert(saved)
                for w in WindowRegistry.all {
                    for t in w.tabs where t.session.id == saved.id { t.apply(edited: saved) }
                }
                if connect { model.open(saved) }
            }
        }
        .confirmationDialog("Close this connected tab?",
                            isPresented: Binding(get: { model.pendingClose != nil }, set: { if !$0 { model.pendingClose = nil } }),
                            presenting: model.pendingClose) { tab in
            Button("Close", role: .destructive) { model.close(tab) }
        } message: { tab in Text("“\(tab.title)” is still connected.") }
        .sheet(isPresented: $model.showShortcuts) { ShortcutsSheet() }
        .overlay(alignment: .top) {
            if model.showPalette {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { model.showPalette = false }
                    CommandPalette(model: model).padding(.top, 60)
                }
            }
        }
        .focusedSceneObject(model)
        .onAppear {
            WindowRegistry.register(model)
            if let token = request?.token {
                if let tab = TabTransfer.pending.removeValue(forKey: token) { model.adopt(tab) }
                if let s = TabTransfer.pendingSessions.removeValue(forKey: token) { model.open(s) }
            }
        }
        .background(WindowCloseGuard(model: model))
        .onDisappear { model.closeAll() }
        .onReceive(NotificationCenter.default.publisher(for: Copilot.openRequestedNotification)) { _ in
            let bound = Copilot.shared.tab
            guard bound == nil ? NSApp.keyWindow?.isKeyWindow == true && model.active != nil
                               : model.tabs.contains(where: { $0 === bound }) else { return }
            if let b = bound { model.select(b.id) }
            withAnimation(.easeOut(duration: 0.15)) { model.revealAI() }
        }
        .onChange(of: model.activeID) { _, _ in updateStats() }
        .onChange(of: model.active?.status) { _, _ in updateStats() }
        .alert("RohaXterm", isPresented: Binding(get: { store.lastError != nil }, set: { if !$0 { store.lastError = nil } })) {
            Button("OK") { store.lastError = nil }
        } message: { Text(store.lastError ?? "") }
    }

    /// Only the visible SSH tab polls its server.
    private func updateStats() {
        for t in model.tabs {
            if t.id == model.activeID, t.status == .connected { t.stats?.start() } else { t.stats?.stop() }
        }
    }

    @ViewBuilder private var content: some View {
        if model.active == nil, let c = model.customerPage {
            CustomerPage(folder: c, model: model).id(c)
        } else if model.active == nil {
            HomeView(model: model)
        } else {
            ZStack(alignment: .top) {
                TabHost(tabs: model.visibleTabs, activeID: model.activeID, layout: model.layout,
                        broadcasting: model.broadcast,
                        exclusionKey: model.tabs.map { $0.excludeFromBroadcast ? "1" : "0" }.joined()) { model.select($0.id) }
                VStack(spacing: 6) {
                    if model.broadcast {
                        Banner(icon: "square.stack.3d.down.forward.fill",
                               text: "MultiExec → \(model.broadcastScope == .visible && model.layout == .single ? "all tabs" : model.broadcastScope.label.lowercased())",
                               tint: .orange) {
                            Picker("", selection: $model.broadcastScope) {
                                ForEach(WindowModel.BroadcastScope.allCases) { Text($0.label).tag($0) }
                            }
                            .labelsHidden().fixedSize()
                            Button("Stop (⇧⌘B)") { model.broadcast = false }
                        }
                    }
                    if let tab = model.active, tab.session.kind != .local {
                        VPNWarningBanner(tab: tab).id(tab.id)
                    }
                    if let tab = model.active, tab.offerSave, tab.status == .connected {
                        SaveSessionBanner(tab: tab, model: model)
                    }
                    if model.focusMode {
                        Banner(icon: "arrow.up.left.and.arrow.down.right", text: "Focus mode", tint: .accentColor) {
                            Button("Exit (⇧⌘↩)") { model.focusMode = false }
                        }
                        .opacity(0.85)
                    }
                }
                .padding(.top, 10)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { withAnimation(.easeOut(duration: 0.15)) { model.showSidebar.toggle() } } label: {
                Image(systemName: "sidebar.left")
            }
            .help("Show or hide the sidebar (⌃⌘S)")
            .accessibilityLabel("Show or hide the sidebar")
            Menu {
                Button { model.editing = .blank() } label: { Label("New Session…", systemImage: "plus.rectangle.on.rectangle") }
                Button { model.openLocal() } label: { Label("Local Shell", systemImage: "apple.terminal") }
                Button { openWindow(value: WindowRequest()) } label: { Label("New Window", systemImage: "macwindow.badge.plus") }
                Divider()
                Button { Importer.pickAndImportMoba() } label: { Label("Import from MobaXterm…", systemImage: "square.and.arrow.down") }
                Button { ImportSources.importSSHConfig() } label: { Label("Import from ~/.ssh/config…", systemImage: "square.and.arrow.down") }
            } label: { Image(systemName: "plus") }
                .menuIndicator(.hidden)
                .help("New session, local shell or window")
                .accessibilityLabel("New session, local shell or window")
        }
        ToolbarItem(placement: .principal) {
            QuickConnectField(model: model)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.broadcast {
                Button { model.broadcast = false } label: {
                    Label("MultiExec", systemImage: "square.stack.3d.down.forward.fill").labelStyle(.titleAndIcon)
                }
                .tint(.orange)
                .buttonStyle(.borderedProminent)
                .help("MultiExec is on: typing goes to several terminals. Click to stop (⇧⌘B)")
            }
            VPNToolbarButton(window: model)
            Button { openWindow(id: "activity") } label: { Image(systemName: "clock.arrow.circlepath") }
                .help("Activity (⇧⌘A)")
                .accessibilityLabel("Activity")
            Menu {
                Picker("Layout", selection: $model.layout) {
                    ForEach(SplitLayout.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("MultiExec — Type in Several Terminals", isOn: $model.broadcast)
                Toggle("Focus Mode", isOn: $model.focusMode)
                Toggle("Classic Icon Bar", isOn: Binding(get: { AppSettings.shared.useIconRail },
                                                         set: { AppSettings.shared.navigatorStyle = $0 ? "rail" : "top" }))
                Toggle("Server Info Bar", isOn: Binding(get: { AppSettings.shared.showServerBar }, set: { AppSettings.shared.showServerBar = $0 }))
            } label: { Image(systemName: model.layout == .single ? "rectangle.split.2x1" : model.layout.symbol) }
                .menuIndicator(.hidden)
                .help("Layout, MultiExec and focus mode")
                .accessibilityLabel("Layout, MultiExec and focus mode")
            Button { withAnimation(.easeOut(duration: 0.15)) { model.toggleAI() } } label: {
                Image(systemName: "sparkles")
                    .symbolVariant(aiVisible ? .fill : .none)
                    .foregroundStyle(aiVisible ? Color.accentColor : .primary)
            }
            .help("AI Copilot (⌃⌘5, ⌘J asks about the selection)")
            .accessibilityLabel("AI Copilot")
        }
    }

    private var aiVisible: Bool {
        settings.aiOnRight ? model.showAI : (model.showSidebar && model.sidebarPane == .ai)
    }

    private func openInNewWindow(_ s: Session) {
        let req = WindowRequest()
        TabTransfer.pendingSessions[req.token] = s
        openWindow(value: req)
    }

    private func moveToNewWindow(_ t: TabItem) {
        let req = WindowRequest()
        model.remove(t)
        TabTransfer.pending[req.token] = t
        openWindow(value: req)
    }
}

// MARK: - Icon rail (classic MobaXterm-style vertical bar; Settings → Appearance → Sidebar navigation)

struct IconRail: View {
    @ObservedObject var model: WindowModel
    @ObservedObject private var live = LiveStatus.shared
    var newWindow: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 4) {
            ForEach(WindowModel.SidebarPane.allCases, id: \.self) { pane in
                if pane == .ai {
                    railButton(pane.symbol, pane.rawValue,
                               active: AppSettings.shared.aiOnRight ? model.showAI : (model.showSidebar && model.sidebarPane == .ai)) {
                        withAnimation(.easeOut(duration: 0.15)) { model.toggleAI() }
                    }
                } else {
                    railButton(pane.symbol, pane.rawValue, active: model.showSidebar && model.sidebarPane == pane, alert: alert(for: pane)) {
                        withAnimation(.easeOut(duration: 0.15)) {
                            if model.sidebarPane == pane { model.showSidebar.toggle() } else { model.sidebarPane = pane; model.showSidebar = true }
                        }
                    }
                }
            }
            railButton("clock.arrow.circlepath", "Activity", active: false) { openWindow(id: "activity") }
            Divider().frame(width: 28).padding(.vertical, 6)
            Menu {
                Button { model.editing = .blank() } label: { Label("New Session…", systemImage: "plus.square.on.square") }
                Button { model.openLocal() } label: { Label("Local Shell", systemImage: "apple.terminal") }
                Divider()
                Button(action: newWindow) { Label("New Window", systemImage: "macwindow.badge.plus") }
                Divider()
                Button { Importer.pickAndImportMoba() } label: { Label("Import from MobaXterm…", systemImage: "square.and.arrow.down") }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "plus").font(.system(size: 16, weight: .medium))
                    Text("New").font(.system(size: 9, weight: .medium))
                }
                .frame(width: 40, height: 36)
                .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 44, height: 40)
            .help("New session, local shell or window")
            Spacer()
            if model.broadcast {
                Image(systemName: "square.stack.3d.down.forward.fill").foregroundStyle(.orange).help("MultiExec is on").accessibilityLabel("MultiExec is on")
                    .padding(.bottom, 6)
            }
            SettingsLink {
                VStack(spacing: 2) {
                    Image(systemName: "gearshape").font(.system(size: 16))
                    Text("Settings").font(.system(size: 9, weight: .medium))
                }
                .frame(width: 44, height: 42)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(HoverButtonStyle())
            .padding(.bottom, 8)
        }
        .padding(.top, 8)
        .frame(width: DS.railWidth)
        .background(DS.rail)
        .overlay(alignment: .trailing) { Rectangle().fill(DS.hairline).frame(width: 1) }
    }

    /// Red/orange dot on Docker and Telecom when the active tab's server has trouble.
    private func alert(for pane: WindowModel.SidebarPane) -> Color? {
        guard let id = model.active?.session.id, let e = live.entry(id), e.connected else { return nil }
        switch pane {
        case .docker: return (e.docker?.problems ?? 0) > 0 ? .red : nil
        case .kube:
            guard let k = e.kube else { return nil }
            return k.problems > 0 ? .red : k.warnings > 0 ? .orange : nil
        case .telecom:
            if e.productProblems > 0 { return .red }
            guard let t = e.telecom else { return nil }
            return t.problems > 0 ? .red : t.warnings > 0 ? .orange : nil
        default: return nil
        }
    }

    private func railButton(_ icon: String, _ label: String, active: Bool, alert: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                TDSymbol(icon, size: 16, weight: active ? .semibold : .regular)
                Text(label).font(.system(size: 9, weight: .medium)).lineLimit(1)
            }
            .frame(width: 40, height: 36)
            .foregroundStyle(active ? Color.accentColor : .secondary)
        }
        .buttonStyle(HoverButtonStyle(active: active))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(Color.accentColor).frame(width: 3, height: 22).offset(x: -6) }
        }
        .overlay(alignment: .topTrailing) {
            if let alert { Circle().fill(alert).frame(width: 7, height: 7).overlay(Circle().stroke(DS.rail, lineWidth: 1.5)).offset(x: -6, y: 3) }
        }
        .help(alert == nil ? label : "\(label): something needs attention on this server")
    }
}

/// Drag to resize the side panel. Measures in window coordinates (the handle
/// itself moves while dragging, so local coordinates would jitter) and only
/// reports the final width for saving when the drag ends.
struct PanelResizeHandle: View {
    let width: Double
    /// For a panel on the right: dragging left makes it wider.
    var invert = false
    var onDrag: (Double) -> Void
    var onEnd: () -> Void
    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        Rectangle().fill(hovering || start != nil ? Color.accentColor.opacity(0.6) : DS.hairline)
            .frame(width: hovering || start != nil ? 2 : 1)
            .overlay(Color.clear.frame(width: 8).contentShape(Rectangle())
                .onHover { inside in
                    hovering = inside
                    if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { v in
                        if start == nil { start = width }
                        let dx = invert ? -v.translation.width : v.translation.width
                        let w = min(invert ? 760 : 560, max(invert ? 280 : 210, (start ?? width) + dx)).rounded()
                        if w != width { onDrag(w) }
                    }
                    .onEnded { _ in start = nil; onEnd() }))
    }
}

struct SidePanel: View {
    @ObservedObject var model: WindowModel
    @ObservedObject private var settings = AppSettings.shared
    var openInNewWindow: (Session) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if !settings.useIconRail {
                NavigatorBar(model: model)
                Rectangle().fill(DS.hairline).frame(height: 1)
            }
            pane
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DS.panel)
        .clipped()   // a pane can never draw over the tabs
    }

    @ViewBuilder private var pane: some View {
        Group {
            switch model.sidebarPane {
            case .sessions:
                SessionTreeView(model: model, openInNewWindow: openInNewWindow)
            case .customers:
                CustomersPanel(model: model)
            case .files:
                if let tab = model.active, let files = tab.files, tab.session.kind == .ssh {
                    VStack(spacing: 0) {
                        PanelHeader(title: "Files", subtitle: tab.session.subtitle)
                        FileBrowserView(model: files).id(tab.id)
                    }
                } else {
                    VStack(spacing: 0) {
                        PanelHeader(title: "Files", subtitle: nil)
                        EmptyPanel(icon: "folder.badge.questionmark", text: "Open an SSH tab and its files appear here, on the same connection.")
                    }
                }
            case .docker:
                ServerPane(tab: model.active, window: model) { tab in
                    if let tab, let d = tab.docker {
                        DockerPanel(model: d, tab: tab, window: model).id(tab.id)
                    } else {
                        PanelHeader(title: "Docker", subtitle: nil)
                        EmptyPanel(icon: DockerWhale.symbolName, text: ServerPaneText.empty(tab, "its Docker containers and compose stacks"))
                    }
                }
            case .telecom:
                ServerPane(tab: model.active, window: model) { tab in
                    if let tab, let t = tab.telecom {
                        TelecomPanel(model: t, tab: tab, window: model).id(tab.id)
                    } else {
                        PanelHeader(title: "Telecom", subtitle: nil)
                        EmptyPanel(icon: "antenna.radiowaves.left.and.right", text: ServerPaneText.empty(tab, "its SCTP associations, Diameter, SIGTRAN and SMPP links"))
                    }
                }
            case .kube:
                ServerPane(tab: model.active, window: model) { tab in
                    if let tab, let c = tab.cloud {
                        KubePanel(model: c, tab: tab, window: model).id(tab.id)
                    } else {
                        PanelHeader(title: "Kubernetes", subtitle: nil)
                        EmptyPanel(icon: "circle.hexagongrid", text: ServerPaneText.empty(tab, "its pods, CronJobs and warnings (needs kubectl there)"))
                    }
                }
            case .aws:
                ServerPane(tab: model.active, window: model) { tab in
                    if let tab, let c = tab.cloud {
                        AWSPanel(model: c, tab: tab, window: model).id(tab.id)
                    } else {
                        PanelHeader(title: "AWS", subtitle: nil)
                        EmptyPanel(icon: "cloud", text: ServerPaneText.empty(tab, "the instance, identity and scheduled jobs (AWS SSM or EC2)"))
                    }
                }
            case .ai:
                CopilotPanel(window: model)
            case .tunnels:
                TunnelsPanel()
            case .snippets:
                SnippetsPanel(window: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Xcode-style navigator: one row of small icons at the top of the sidebar.
struct NavigatorBar: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var settings = AppSettings.shared

    private var panes: [WindowModel.SidebarPane] {
        WindowModel.SidebarPane.allCases.filter { $0 != .ai || !settings.aiOnRight }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(panes, id: \.self) { pane in
                let on = model.sidebarPane == pane
                Button { withAnimation(.easeOut(duration: 0.12)) { model.sidebarPane = pane } } label: {
                    TDSymbol(pane.symbol, size: 13, weight: on ? .semibold : .regular)
                        .symbolVariant(on ? .fill : .none)
                        .foregroundStyle(on ? Color.accentColor : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(pane.rawValue)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
    }
}

struct PanelHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title.uppercased()).font(.system(size: 10.5, weight: .bold)).kerning(0.6).foregroundStyle(.secondary)
                if let subtitle { Text(subtitle).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1) }
            }
            Spacer()
            trailing
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(title: String, subtitle: String?) { self.init(title: title, subtitle: subtitle) { EmptyView() } }
}

struct EmptyPanel: View {
    let icon: String
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            TDSymbol(icon, size: 28, weight: .light)
            Text(text).font(.callout).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Tab strip

struct TabStrip: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var store = SessionStore.shared
    var moveToNewWindow: (TabItem) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button { model.goHome() } label: {
                Image(systemName: "house.fill").font(.system(size: 12))
                    .frame(width: 34, height: DS.tabHeight)
                    .foregroundStyle(model.activeID == nil && model.customerPage == nil ? Color.accentColor : .secondary)
                    .background(model.activeID == nil && model.customerPage == nil ? Color.primary.opacity(0.06) : .clear)
            }
            .buttonStyle(.plain)
            .help("Home")
            Rectangle().fill(DS.hairline).frame(width: 1, height: 18)
            if let c = model.customerPage {
                HStack(spacing: 6) {
                    FolderIcon(path: [c], meta: SessionStore.shared.meta([c]), open: false, size: 16)
                    Text(CustomerInfo.name(c)).font(.system(size: 12, weight: model.activeID == nil ? .semibold : .regular)).lineLimit(1)
                    Button { model.customerPage = nil } label: { Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).frame(height: DS.tabHeight)
                .background(model.activeID == nil ? Color.primary.opacity(0.07) : .clear)
                .overlay(alignment: .top) { if model.activeID == nil { Rectangle().fill(Color.accentColor).frame(height: 2) } }
                .contentShape(Rectangle())
                .onTapGesture { model.activeID = nil }
                Rectangle().fill(DS.hairline).frame(width: 1, height: 18)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(Array(model.tabs.enumerated()), id: \.element.id) { i, tab in
                            TabChip(tab: tab, index: i, model: model, moveToNewWindow: moveToNewWindow)
                                .id(tab.id)
                                .draggable(tab.id.uuidString)
                                .dropDestination(for: String.self) { items, _ in accept(items, before: tab) }
                        }
                        Color.clear.frame(width: 30, height: DS.tabHeight)
                            .contentShape(Rectangle())
                            .dropDestination(for: String.self) { items, _ in accept(items, before: nil) }
                            .onTapGesture(count: 2) { model.openLocal() }
                    }
                }
                .onChange(of: model.activeID) { _, id in if let id { withAnimation { proxy.scrollTo(id) } } }
            }

            Menu {
                Button("Local Terminal") { model.openLocal() }
                Button("New Session…") { model.editing = .blank() }
                if !store.recent.isEmpty {
                    Divider()
                    ForEach(store.recent.prefix(8)) { s in Button(s.name) { model.open(s) } }
                }
            } label: {
                Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.horizontal, 10)
            .help("New tab")
        }
        .frame(height: DS.tabHeight)
        .background(DS.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(DS.hairline).frame(height: 1) }
    }

    /// Reorders, or pulls a tab over from another window.
    private func accept(_ items: [String], before target: TabItem?) -> Bool {
        guard let s = items.first, let id = UUID(uuidString: s), let (src, tab) = WindowRegistry.owner(of: id) else { return false }
        if tab === target { return false }
        src.remove(tab)
        let idx = target.flatMap { t in model.tabs.firstIndex { $0 === t } } ?? model.tabs.count
        model.tabs.insert(tab, at: idx)
        tab.window = model
        model.select(tab.id)
        return true
    }
}

struct TabChip: View {
    @ObservedObject var tab: TabItem

    var tabTooltip: String {
        var lines = [tab.title, tab.session.subtitle]
        if let e = LiveStatus.shared.entry(tab.session.id), tab.status == .connected {
            if let d = e.docker { lines.append("Docker: \(d.up) of \(d.total) containers running\(d.problems > 0 ? " · \(d.problems) with problems" : "")") }
            if let t = e.telecom { lines.append("Telecom: \(t.up) of \(t.total) up\(t.problems > 0 ? " · \(t.problems) down" : "")\(t.warnings > 0 ? " · \(t.warnings) degraded" : "")") }
        }
        if index < 9 { lines.append("⌘\(index + 1)") }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    let index: Int
    @ObservedObject var model: WindowModel
    var moveToNewWindow: (TabItem) -> Void
    @ObservedObject private var live = LiveStatus.shared
    @State private var hover = false
    @State private var renaming = false
    @State private var newTitle = ""

    var active: Bool { tab.id == model.activeID }
    var visible: Bool { model.visibleTabIDs.contains(tab.id) }

    var body: some View {
        HStack(spacing: 7) {
            StatusDot(status: tab.status)
                .overlay { if tab.hasActivity && !active { Circle().stroke(Color.accentColor, lineWidth: 2).frame(width: 11, height: 11) } }
            Text(tab.title).lineLimit(1).font(.system(size: 12, weight: active ? .medium : .regular))
                .foregroundStyle(active ? .primary : .secondary)
                .frame(maxWidth: 200, alignment: .leading)
            if tab.status == .connected { LiveBadges(entry: live.entry(tab.session.id), problemsOnly: true) }
            if tab.logURL != nil { Circle().fill(.red).frame(width: 5, height: 5).help("Logging to file") }
            if tab.excludeFromBroadcast && model.broadcast { Image(systemName: "nosign").font(.system(size: 9)).foregroundStyle(.orange) }
            ZStack {
                if hover || active {
                    Button { model.requestClose(tab) } label: {
                        Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(HoverButtonStyle())
                    .padding(-6)
                }
            }
            .frame(width: 14)
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: DS.tabHeight)
        .background(active ? Color.primary.opacity(0.07) : visible ? Color.primary.opacity(0.035) : hover ? Color.primary.opacity(0.03) : .clear)
        .overlay(alignment: .top) {
            if active {
                Rectangle().fill(TagColor.of(tab.session.color) == .none ? Color.accentColor : TagColor.of(tab.session.color).color)
                    .frame(height: 2)
            }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(DS.hairline).frame(width: 1, height: 18) }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { model.select(tab.id) }
        .contextMenu { TabMenu(tab: tab, model: model, moveToNewWindow: moveToNewWindow, rename: { newTitle = tab.title; renaming = true }) }
        .alert("Rename tab", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Rename") { if !newTitle.isEmpty { tab.title = newTitle } }
            Button("Cancel", role: .cancel) {}
        }
        .help(tabTooltip)
    }
}

/// Everything MobaXterm offers on a tab, in one menu.
struct TabMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var tab: TabItem
    @ObservedObject var model: WindowModel
    var moveToNewWindow: (TabItem) -> Void
    var rename: () -> Void

    var body: some View {
        Button("Duplicate Tab") { model.duplicate(tab) }
        Button("Reconnect") { tab.reconnect() }.disabled(tab.status.isLive)
        Button("Rename Tab…", action: rename)
        if tab.session.kind != .local {
            Button("Connection History…") {
                ActivityRouter.shared.sessionFilter = (tab.session.id, tab.title)
                openWindow(id: "activity")
            }
        }
        if tab.isSaved { Button("Edit Session…") { model.editing = SessionStore.shared.session(tab.session.id) } }
        else if tab.session.kind != .local { Button("Save as Session…") { model.editing = tab.session } }
        Divider()
        Button("Detach to New Window") { moveToNewWindow(tab) }
        Button("Full Screen Terminal") {
            model.select(tab.id); model.focusMode = true
            NSApp.keyWindow.map { if !$0.styleMask.contains(.fullScreen) { $0.toggleFullScreen(nil) } }
        }
        Menu("Split View") {
            ForEach(SplitLayout.allCases) { l in Button(l.label) { model.select(tab.id); model.layout = l } }
        }
        if tab.hasTerminal {
            Divider()
            Button("Ask AI About Selection") { model.select(tab.id); Copilot.shared.ask(about: tab.terminal?.getSelection() ?? "", from: tab) }
            Button("Explain Selection with AI") { model.select(tab.id); Copilot.explainSelection(tab: tab) }
            Divider()
            Button("Find…") { model.select(tab.id); tab.find() }
            Button("Copy All Text") { tab.copyAll() }
            Button("Save Output to File…") { tab.saveOutput() }
            Button(tab.logURL != nil ? "Stop Logging" : "Log Output to File") { tab.toggleLogging() }
            if let url = tab.logURL { Button("Show Log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
            Menu("Font Size") {
                Button("Bigger") { tab.zoom(1) }
                Button("Smaller") { tab.zoom(-1) }
                Button("Default") { tab.zoom(0) }
            }
            Button("Clear Scrollback") { tab.clearScrollback() }
            Button("Reset Terminal") { tab.resetTerminal() }
            Toggle("Exclude from MultiExec", isOn: Binding(get: { tab.excludeFromBroadcast }, set: { tab.excludeFromBroadcast = $0 }))
            Toggle("Highlight Keywords", isOn: Binding(get: { tab.highlightKeywords }, set: { tab.highlightKeywords = $0 }))
        }
        if tab.session.kind == .ssh {
            Divider()
            Button("Open SFTP Tab") { var s = tab.session; s.kind = .sftp; s.id = UUID(); model.open(s) }
            Button("Copy Host") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(tab.session.host, forType: .string)
            }
        }
        Divider()
        Button("Close Tabs to the Right") { model.closeToRight(tab) }
        Button("Close Other Tabs") { model.closeOthers(tab) }
        Button("Close Tab") { model.requestClose(tab) }
    }
}

// MARK: - Banners

struct Banner<Actions: View>: View {
    let icon: String
    let text: String
    let tint: Color
    @ViewBuilder var actions: Actions
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.system(size: 12, weight: .medium))
            actions.controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.ultraThickMaterial, in: Capsule())
        .overlay(Capsule().stroke(tint.opacity(0.4)))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
    }
}

struct SaveSessionBanner: View {
    @ObservedObject var tab: TabItem
    @ObservedObject var model: WindowModel
    var body: some View {
        Banner(icon: "bookmark.fill", text: "Save “\(tab.session.subtitle)” as a session?", tint: .accentColor) {
            Button("Save…") { model.editing = tab.session }
                .buttonStyle(.borderedProminent)
            Button("Not now") { tab.offerSave = false }
        }
    }
}

// MARK: - Quick connect

/// Searches saved sessions as you type; Enter opens the top match or connects
/// to user@host:port directly.
struct QuickConnectField: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var store = SessionStore.shared
    @State private var text = ""
    @State private var showMatches = false
    @FocusState private var focused: Bool

    var matches: [Session] {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        return store.library.sessions.filter {
            $0.name.lowercased().contains(q) || $0.host.lowercased().contains(q) || $0.folder.joined(separator: " ").lowercased().contains(q)
        }
        .prefix(8).map { $0 }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.horizontal.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            TextField("Quick connect (⌘L) — search sessions or user@host:port", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .focused($focused)
                .onSubmit(connect)
                .onChange(of: model.quickConnectFocus) { _, _ in focused = true }
                .onExitCommand { text = ""; focused = false }
                .onChange(of: text) { _, _ in showMatches = !matches.isEmpty }
        }
        .padding(.horizontal, 10)
        .frame(width: 420, height: 26)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(focused ? Color.accentColor.opacity(0.6) : DS.hairline))
        .popover(isPresented: $showMatches, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(matches) { s in
                    Button { open(s) } label: {
                        HStack(spacing: 8) {
                            SessionBadge(symbol: s.symbol, color: s.color, size: 18, os: s.osLogo)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(s.name).font(.system(size: 12)).lineLimit(1)
                                Text(([s.subtitle] + (s.folder.isEmpty ? [] : [s.folder.joined(separator: " › ")])).joined(separator: "  ·  "))
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverButtonStyle())
                }
            }
            .padding(6)
            .frame(width: 420)
            
        }
    }

    private func open(_ s: Session) {
        model.open(s); text = ""; showMatches = false
    }

    private func connect() {
        if let first = matches.first { open(first); return }
        if let s = SSMCommand.quickSession(text) ?? SSHCommand.quickSession(text) { model.open(s); text = ""; showMatches = false }
    }
}

// MARK: - Home

struct HomeView: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var store = SessionStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        AppMark(size: 40)
                        Text("RohaXterm").font(.system(size: 24, weight: .semibold))
                    }
                    Text("Press ⌘L to find a session or type user@host, or pick up where you left off.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Button { model.editing = .blank() } label: { Label("New Session", systemImage: "plus") }
                    Button { model.openLocal() } label: { Label("Local Shell", systemImage: "apple.terminal") }
                    Button { model.sidebarPane = .customers; model.showSidebar = true } label: { Label("Customers", systemImage: "building.2").imageScale(.medium) }
                }
                .controlSize(.large)

                if !store.recent.isEmpty {
                    section("Recent") {
                        ForEach(store.recent.prefix(8)) { s in RecentRow(session: s) { model.open(s) } }
                    }
                }

                section(nil) { RecentActivityList() }
            }
            .padding(.horizontal, 40).padding(.vertical, 34)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(DS.canvas)
    }

    private func section<C: View>(_ title: String?, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title).font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            }
            content()
        }
        .padding(.bottom, 4)
        .background(DS.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DS.hairline))
    }
}

/// Help → Keyboard Shortcuts.
struct ShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let groups: [(String, [(String, String)])] = [
        ("Sessions & tabs", [("⌘T", "Local shell"), ("⌘L", "Quick connect"), ("⇧⌘N", "New session"), ("⌘N", "New window"), ("⌘W", "Close tab"),
                             ("⌘1…9", "Jump to tab"), ("⇧⌘[ ⇧⌘]", "Previous / next tab"), ("⇧⌘R", "Reconnect"), ("⌥⌘M", "Detach tab")]),
        ("Terminal", [("⌘F", "Find"), ("⌘= ⌘-", "Font size"), ("⌘K", "Clear scrollback"), ("⇧⌘C", "Copy all text"),
                      ("⇧⌘L", "Log to file"), ("⌥⌘H", "Keyword highlighting")]),
        ("Layout", [("⌥⌘1…4", "Single / split / grid"), ("⌥⌘ arrows", "Move between panes"), ("⇧⌘B", "MultiExec"),
                    ("⇧⌘↩", "Focus mode"), ("⌃⌘S", "Sidebar")]),
        ("Tools", [("⌘J", "Ask AI about selection"), ("⌃⌘5", "AI panel"), ("⇧⌘A", "Activity"), ("⌃⌘0", "Customers")]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard Shortcuts").font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 16) {
                GridRow(alignment: .top) { col(0); col(1) }
                GridRow(alignment: .top) { col(2); col(3) }
            }
            Text("Select text to copy · right-click to paste · drag tabs between windows").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24)
        .frame(width: 600)
    }

    private func col(_ i: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(groups[i].0).font(.headline)
            ForEach(groups[i].1, id: \.0) { k, label in
                HStack {
                    Text(k).font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct RecentRow: View {
    let session: Session
    let open: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                SessionBadge(symbol: session.symbol, color: session.color.isEmpty ? SessionLabel.envColor(session) : session.color, size: 22, os: session.osLogo)
                VStack(alignment: .leading, spacing: 1) {
                    Text(SessionLabel.title(session)).font(.system(size: 12.5)).lineLimit(1)
                    Text(session.subtitle).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(session.folder.first.map(FolderLabel.clean) ?? "").font(.system(size: 11)).foregroundStyle(.secondary)
                    .frame(width: 150, alignment: .trailing).lineLimit(1)
                if let d = session.lastUsed {
                    Text(d, format: .relative(presentation: .named, unitsStyle: .abbreviated)).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(hover ? DS.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// The app's logo, drawn in SwiftUI (matches the app icon).
struct AppMark: View {
    var size: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.08)], startPoint: .top, endPoint: .bottom))
            .overlay(
                Text("›_").font(.system(size: size * 0.42, weight: .bold, design: .monospaced))
                    .foregroundStyle(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: .cyan.opacity(0.6), radius: size * 0.08)
            )
            .overlay(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).stroke(Color.primary.opacity(0.12)))
            .frame(width: size, height: size)
    }
}

/// Wraps a server panel so it redraws when the tab gains or loses its readers (a Local shell
/// that starts or ends an ssh), with the link bar on top for Local shell tabs.
struct ServerPane<Content: View>: View {
    let tab: TabItem?
    @ObservedObject var window: WindowModel
    @ViewBuilder var content: (TabItem?) -> Content

    var body: some View {
        if let tab { Observed(tab: tab, window: window, content: content) } else { VStack(spacing: 0) { content(nil) } }
    }

    private struct Observed: View {
        @ObservedObject var tab: TabItem
        @ObservedObject var window: WindowModel
        let content: (TabItem?) -> Content
        var body: some View {
            VStack(spacing: 0) {
                ShellLinkBar(tab: tab, window: window)
                content(tab)
            }
        }
    }
}

enum ServerPaneText {
    @MainActor static func empty(_ tab: TabItem?, _ what: String) -> String {
        if let tab, tab.session.kind == .local {
            return tab.shellSSHTarget == nil
                ? "This is a Local shell. Run ssh to one of your saved servers here, or open an SSH tab, to see \(what)."
                : "Not a saved session, so RohaXterm can't read it. Save it, or open it as an SSH tab, to see \(what)."
        }
        return "Open an SSH tab to see \(what)."
    }
}
